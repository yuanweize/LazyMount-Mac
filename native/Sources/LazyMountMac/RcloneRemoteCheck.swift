import Foundation

public enum RcloneRemoteResult: String, Codable, Sendable, Equatable {
    case verified, networkUnreachable, authenticationFailed, pathNotFound, configurationLocked
    case executableUnavailable, failed
}

/// Lists the top level of the configured remote with the user's own Rclone
/// configuration: network, provider login and path in one read-only request.
/// No mount, cache or control endpoint is involved.
public enum RcloneRemoteCheck {
    public static func run(_ profile: RcloneProfile) async -> RcloneRemoteResult {
        await Task.detached(priority: .userInitiated) { runBlocking(profile) }.value
    }

    static func runBlocking(_ profile: RcloneProfile) -> RcloneRemoteResult {
        guard let executable = RcloneDependencies.canonicalExecutable(profile.executable),
              !profile.remote.isEmpty, profile.remote.contains(":") else { return .executableUnavailable }
        var arguments = ["lsf", "--max-depth", "1", "--contimeout", "10s", "--timeout", "20s",
                         "--low-level-retries", "1", "--retries", "1", "--ask-password=false"]
        if !profile.configPath.isEmpty { arguments += ["--config", profile.configPath] }
        arguments.append(profile.remote)
        guard let result = try? ToolProcess.run(executable, arguments, captureErrors: true) else { return .failed }
        if result.status == 0 { return .verified }
        return classify(String(decoding: result.stderr, as: UTF8.self))
    }

    static func classify(_ output: String) -> RcloneRemoteResult {
        let text = output.lowercased()
        func has(_ markers: String...) -> Bool { markers.contains { text.contains($0) } }
        if has("config password", "configuration is encrypted", "unable to decrypt") { return .configurationLocked }
        if has("unable to authenticate", "authentication failed", "permission denied (publickey",
               "401", "403", "invalid_grant", "unauthorized", "access denied", "login failed",
               "wrong password", "invalidaccesskeyid", "signaturedoesnotmatch") { return .authenticationFailed }
        if has("directory not found", "not found", "no such file", "doesn't exist", "nosuchbucket") { return .pathNotFound }
        if has("dial tcp", "no such host", "i/o timeout", "connection refused", "network is unreachable",
               "no route to host", "couldn't connect", "context deadline exceeded", "tls handshake timeout") {
            return .networkUnreachable
        }
        return .failed
    }
}
