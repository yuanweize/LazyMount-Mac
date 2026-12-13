import CryptoKit
import Foundation
import Security

/// Foreground entry points. The existing Internet Password is only read
/// after an explicit user action, using macOS's item-level consent prompt.
public enum SMBCredentialProvisioning {
    private static let servicePrefix = "org.lazymount.native.smb."

    public static func prepare(for profile: SMBProfile, password: String? = nil,
                               worker: WorkerProcess = WorkerProcess()) async throws -> CredentialReference {
        if let password, password.isEmpty || password.utf8.count > 4096 {
            throw ProductionBackendError.authenticationUnavailable
        }
        try validateWorker(worker.executable)
        // The helper alone creates the item. Its own code identity owns the
        // Keychain ACL. Only a nonsecret opaque reference travels back.
        for await event in worker.run(.prepareSMBCredential(profile, password),
                                      timeout: .seconds(90), reply: IOReply.self) {
            switch event {
            case .timedOut: continue
            case .exited(let result):
                let reply = try result.get()
                if let failure = reply.production?.error { throw failure }
                if let reference = reply.credentialReference { return reference }
                throw ProductionBackendError.invalidReply
            }
        }
        throw CancellationError()
    }

    static func store(_ password: String?, for profile: SMBProfile) throws -> CredentialReference {
        let secret: String
        if let password { secret = password }
        else {
            secret = try Keychain.smbPassword(host: profile.host, port: profile.port, share: profile.share,
                                              account: profile.account, allowInteraction: true)
        }
        guard !secret.isEmpty, secret.utf8.count <= 4096 else {
            throw ProductionBackendError.authenticationUnavailable
        }
        let reference = CredentialReference(service: service(for: profile), account: UUID().uuidString.lowercased())
        var attrs = identity(reference)
        attrs[kSecAttrLabel as String] = "LazyMount SMB connection"
        attrs[kSecValueData as String] = Data(secret.utf8)
        try require(SecItemAdd(attrs as CFDictionary, nil))
        return reference
    }

    private static func validateWorker(_ worker: URL) throws {
        guard let path = RcloneDependencies.canonicalExecutable(worker.path),
              worker.lastPathComponent == "lazymount-io" else {
            throw ProductionBackendError.authenticationUnavailable
        }
        var code: SecStaticCode?
        try require(SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code))
        guard let code else { throw ProductionBackendError.authenticationUnavailable }
        try require(SecStaticCodeCheckValidity(code, [], nil))
    }

    public static func forgetUncommitted(_ reference: CredentialReference,
                                         worker: WorkerProcess = WorkerProcess()) async {
        for await event in worker.run(.discardSMBCredential(reference), timeout: .seconds(5), reply: IOReply.self) {
            if case .exited = event { return }
        }
    }

    static func discard(_ reference: CredentialReference) throws {
        guard isManaged(reference) else { return }
        let saved = try NativeConfiguration.load()
        guard saved.profiles?.values.contains(where: { $0.smb?.credential == reference }) != true
        else { throw ProductionBackendError.unauthorized }
        let status = SecItemDelete(identity(reference) as CFDictionary)
        if status != errSecItemNotFound { try require(status) }
    }

    static func isManaged(_ reference: CredentialReference) -> Bool {
        reference.service.hasPrefix(servicePrefix) && UUID(uuidString: reference.account) != nil
    }

    static func applies(_ reference: CredentialReference, to profile: SMBProfile) -> Bool {
        isManaged(reference) && reference.service == service(for: profile)
    }

    static func usesManagedNamespace(_ reference: CredentialReference) -> Bool {
        reference.service.hasPrefix(servicePrefix)
    }

    private static func service(for profile: SMBProfile) -> String {
        let fields = [profile.host.lowercased(), String(profile.port), profile.share, profile.account]
        let material = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return servicePrefix + SHA256.hash(data: Data(material.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func identity(_ reference: CredentialReference) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: reference.service, kSecAttrAccount as String: reference.account]
    }

    private static func require(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NetFSError(status: status) }
    }
}
