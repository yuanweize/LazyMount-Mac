import AMSMB2
import Foundation

/// Outcome of a real SMB login against the configured share, separate from
/// Keychain access and from the mounted session.
public enum SMBAuthenticationResult: String, Codable, Sendable, Equatable {
    /// TCP connected, the server accepted the login and the share root was listed.
    case verified
    /// No TCP connection to the server and port.
    case networkUnreachable
    /// The server rejected the account or password.
    case authenticationFailed
    /// The login worked, but the account may not open this share.
    case accessDenied
    /// The server has no share with this name.
    case shareNotFound
    /// No saved password exists for this connection.
    case credentialMissing
    /// The saved item exists, but macOS requires an approval for this worker.
    case keychainApprovalRequired
    /// Anything else, including timeouts after connecting.
    case failed
}

/// Runs inside the worker. Opens a separate, read-only SMB2 session with no
/// mount, lists only the share root and disconnects. Production mounts and
/// their sessions are not touched.
enum SMBAuthenticationCheck {
    static func run(_ profile: SMBProfile, password supplied: String?) async -> SMBAuthenticationResult {
        guard await TCPProbe.reachable(host: profile.host, port: profile.port, timeout: .seconds(5)) else {
            return .networkUnreachable
        }
        let password: String
        if let supplied {
            guard !supplied.isEmpty, supplied.utf8.count <= 4096 else { return .credentialMissing }
            password = supplied
        } else {
            do {
                guard let saved = try Keychain.smbMountPassword(profile) else { return .keychainApprovalRequired }
                password = saved
            } catch {
                switch ProductionWorker.classify(error) {
                case .keychainAuthorizationRequired: return .keychainApprovalRequired
                case .authenticationUnavailable: return .credentialMissing
                default: return .failed
                }
            }
        }
        guard let url = profile.url,
              let client = SMB2Manager(url: url, credential: URLCredential(
                user: profile.account, password: password, persistence: .none)) else { return .failed }
        client.timeout = 15
        // Step 1: login and share enumeration over IPC$. Some servers refuse
        // enumeration to ordinary accounts, so a failure here is only
        // conclusive after the share itself also refuses the login.
        var shares: [String]?
        var loginError: Error?
        do { shares = try await client.listShares().map(\.name) }
        catch { loginError = error }
        if let shares, !shares.contains(where: { $0.caseInsensitiveCompare(profile.share) == .orderedSame }) {
            return .shareNotFound
        }
        // Step 2: the configured share, read-only listing of its root.
        do {
            try await client.connectShare(name: profile.share)
        } catch {
            if shares == nil, let loginError, isLoginRefusal(loginError), isLoginRefusal(error) {
                return .authenticationFailed
            }
            let result = classify(error)
            // A login that enumerated shares cannot be a wrong password.
            if shares != nil, result == .authenticationFailed { return .accessDenied }
            return result
        }
        let listed: SMBAuthenticationResult
        do {
            _ = try await client.contentsOfDirectory(atPath: "")
            listed = .verified
        } catch {
            listed = classify(error) == .accessDenied ? .accessDenied : .failed
        }
        try? await client.disconnectShare(gracefully: true)
        return listed
    }

    /// Statuses a server uses to reject a login: libsmb2 maps LOGON_FAILURE to
    /// ECONNREFUSED, and servers commonly answer a wrong password with
    /// ACCESS_DENIED (EACCES) or a privilege error (EPERM).
    static func isLoginRefusal(_ error: Error) -> Bool {
        let code = (error as? POSIXError)?.code.rawValue ?? Int32((error as NSError).code)
        return [ECONNREFUSED, EAUTH, EACCES, EPERM].contains(code)
    }

    /// libsmb2 maps STATUS_LOGON_FAILURE to ECONNREFUSED. TCP reachability was
    /// already established, so a refusal at this point is a rejected login.
    static func classify(_ error: Error) -> SMBAuthenticationResult {
        let ns = error as NSError
        let code = (error as? POSIXError)?.code.rawValue ?? Int32(ns.code)
        // libsmb2 names the failing phase. Servers commonly answer a wrong
        // password with ACCESS_DENIED during session setup.
        let text = ([ns.localizedDescription] + ns.userInfo.values.compactMap { $0 as? String }).joined(separator: " ")
        if text.contains("Session setup failed") {
            return [ENETDOWN, ENETUNREACH, EHOSTUNREACH, ETIMEDOUT].contains(code) ? .networkUnreachable : .authenticationFailed
        }
        if text.contains("Tree Connect failed") {
            return code == ENOENT ? .shareNotFound : code == EACCES || code == EPERM ? .accessDenied : .failed
        }
        switch code {
        case ECONNREFUSED, EAUTH: return .authenticationFailed
        case EACCES, EPERM: return .accessDenied
        case ENOENT: return .shareNotFound
        case ENETDOWN, ENETUNREACH, EHOSTUNREACH: return .networkUnreachable
        default: return .failed
        }
    }
}
