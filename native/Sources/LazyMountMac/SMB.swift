import Foundation
import NetFS
import Network
import Security
import LocalAuthentication
import Darwin

struct NetFSError: Error { let status: Int32 }

enum Keychain {
    static func password(service: String, account: String, allowInteraction: Bool = false) throws -> String {
        try data([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ], allowInteraction: allowInteraction)
    }

    static func smbPassword(host: String, port: UInt16, share: String, account: String,
                            searchList: [SecKeychain]? = nil, allowInteraction: Bool = false) throws -> String {
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        var query: [String: Any] = [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrServer as String: host,
            kSecAttrProtocol as String: kSecAttrProtocolSMB,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecReturnPersistentRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecUseAuthenticationContext as String: context
        ]
        if let searchList { query[kSecMatchSearchList as String] = searchList }
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status == errSecSuccess else { throw NetFSError(status: status) }
        let rows = value as? [[String: Any]] ?? (value as? [String: Any]).map { [$0] } ?? []
        let ranked = rows.compactMap { row -> (Int, Data)? in
            let itemPort = row[kSecAttrPort as String] as? Int ?? 0
            let itemPath = row[kSecAttrPath as String] as? String ?? ""
            let sharePath = itemPath.hasPrefix("/") ? String(itemPath.dropFirst()) : itemPath
            guard (itemPort == Int(port) || (port == 445 && itemPort == 0)),
                  sharePath.isEmpty || sharePath == share,
                  let reference = row[kSecValuePersistentRef as String] as? Data
            else { return nil }
            let rank = (sharePath == share ? 2 : 0) + (itemPort == Int(port) ? 1 : 0)
            return (rank, reference)
        }
        guard let bestRank = ranked.map(\.0).max() else { throw NetFSError(status: errSecItemNotFound) }
        let matches = ranked.filter { $0.0 == bestRank }
        guard matches.count == 1, let reference = matches.first?.1 else {
            throw ProductionBackendError.authenticationUnavailable
        }
        var selection: [String: Any] = [kSecValuePersistentRef as String: reference]
        if let searchList { selection[kSecMatchSearchList as String] = searchList }
        return try data(selection, allowInteraction: allowInteraction)
    }

    static func ensureServicePassword(service: String, account: String) throws -> String {
        do { return try password(service: service, account: account) }
        catch let error as NetFSError where error.status == errSecItemNotFound {
            var random = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
                throw ProductionBackendError.authenticationUnavailable
            }
            let secret = Data(random).base64EncodedString()
            let status = SecItemAdd([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrLabel as String: "LazyMount Rclone Remote Control",
                kSecValueData as String: Data(secret.utf8)
            ] as CFDictionary, nil)
            if status == errSecDuplicateItem { return try password(service: service, account: account) }
            guard status == errSecSuccess else { throw NetFSError(status: status) }
            return secret
        }
    }

    static func smbMountPassword(_ profile: SMBProfile) throws -> String? {
        if let reference = profile.credential {
            return try password(service: reference.service, account: reference.account)
        }
        do {
            return try smbPassword(host: profile.host, port: profile.port, share: profile.share,
                                   account: profile.account)
        } catch let error as NetFSError where error.status == errSecInteractionNotAllowed {
            // NetAuth can consult the existing item under its own ACL.
            return nil
        }
    }

    private static func data(_ match: [String: Any], allowInteraction: Bool = false) throws -> String {
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction
        var query = match
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        guard status == errSecSuccess, let bytes = value as? Data,
              let password = String(data: bytes, encoding: .utf8), !password.isEmpty
        else { throw NetFSError(status: status) }
        return password
    }
}

enum TCPProbe {
    static func reachable(host: String, port: UInt16, timeout: DispatchTimeInterval = .seconds(3)) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: port) else { return false }
        let queue = DispatchQueue(label: "org.lazymount.tcp-probe")
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        return await withCheckedContinuation { waiter in
            let result = TCPResult(connection: connection, waiter: waiter)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: result.finish(true)
                case .failed, .cancelled: result.finish(false)
                default: break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { result.finish(false) }
            connection.start(queue: queue)
        }
    }

    private final class TCPResult: @unchecked Sendable {
        private let connection: NWConnection
        private var waiter: CheckedContinuation<Bool, Never>?
        // The connection's serial dispatch queue also runs the deadline.
        init(connection: NWConnection, waiter: CheckedContinuation<Bool, Never>) {
            self.connection = connection
            self.waiter = waiter
        }
        func finish(_ reachable: Bool) {
            guard let waiter else { return }
            self.waiter = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            waiter.resume(returning: reachable)
        }
    }
}

enum NetFSMounter {
    static func mount(url: URL, point: String, account: String, keychainService: String? = nil,
                      fixturePassword: String? = nil) async throws {
        guard let host = url.host else { throw FixtureError.targetUnsafe }
        let password: String
        if let keychainService { password = try Keychain.password(service: keychainService, account: account) }
        else if let fixturePassword, host == "127.0.0.1", account == "lazymountfixture" { password = fixturePassword }
        else { throw NetFSError(status: errSecParam) }
        try await mount(url: url, point: point, account: account, password: password,
                        explicitDirectory: true, allowLoopback: fixturePassword != nil, browse: false)
    }

    static func mount(url: URL, point: String, account: String, password: String?,
                      explicitDirectory: Bool, allowLoopback: Bool = false, browse: Bool = true,
                      readOnly: Bool = false, requireFreshSession: Bool = false,
                      beforeRequest: () async throws -> Void = {}) async throws {
        guard let target = URLComponents(url: url, resolvingAgainstBaseURL: false),
              target.scheme == "smb", let host = target.host, target.user == nil, target.password == nil,
              target.query == nil, target.fragment == nil, target.path.split(separator: "/").count == 1
        else { throw FixtureError.targetUnsafe }
        let port = target.port ?? 445
        guard let tcpPort = UInt16(exactly: port), await TCPProbe.reachable(host: host, port: tcpPort)
        else { throw NetFSError(status: ENETUNREACH) }
        let session = CFDictionaryCreateMutableCopy(nil, 0, [
            "UIOption": "NoUI", "AllowLoopback": allowLoopback,
            "ForceNewSession": requireFreshSession || password != nil
        ] as CFDictionary)
        let flags = MNT_NODEV | MNT_NOSUID | (browse ? 0 : MNT_DONTBROWSE) | (readOnly ? MNT_RDONLY : 0)
        let options = CFDictionaryCreateMutableCopy(nil, 0, [
            "MountAtMountDir": explicitDirectory, "AllowSubMounts": false,
            "MountFlags": flags, "SoftMount": false
        ] as CFDictionary)
        let mountPath = explicitDirectory ? URL(fileURLWithPath: point, isDirectory: true) : nil
        let queue = DispatchQueue(label: "org.lazymount.netfs")
        try await beforeRequest()
        let paths: [String] = try await withCheckedThrowingContinuation { waiter in
            var requestID: AsyncRequestID?
            let status = NetFSMountURLAsync(url as CFURL, mountPath as CFURL?,
                                            account as CFString?, password as CFString?,
                                            session, options, &requestID, queue) { status, _, points in
                if status == 0 { waiter.resume(returning: points as? [String] ?? []) }
                else { waiter.resume(throwing: NetFSError(status: status)) }
            }
            if status != 0 { waiter.resume(throwing: NetFSError(status: status)) }
            // Cancel suppresses the completion block. Keep waiting for the
            // definitive callback, with the caller's timeout and journal held.
        }
        guard paths.count == 1, let mountedPath = paths.first,
              URL(fileURLWithPath: mountedPath).path == point else { throw FixtureError.identityMismatch }
    }
}

extension FixtureWorker {
    private static func smbTarget(_ port: UInt16?) throws -> URL {
        guard let port, port > 1024, let url = URL(string: "smb://127.0.0.1:\(port)/lazymountfixture")
        else { throw FixtureError.targetUnsafe }
        return url
    }

    private static func verifiedSMB(_ fixture: FixtureDirectory, port: UInt16?) async throws -> NativeMount {
        let target = try smbTarget(port)
        let inventory = try await NativeInventory().capture()
        let rows = inventory.mounts.filter { $0.mountPoint == fixture.smbPoint }
        guard rows.count == 1, let mount = rows.first, mount.filesystem == "smbfs",
              let source = URLComponents(string: "smb:" + mount.source),
              source.host == target.host, source.port == target.port,
              source.user == "lazymountfixture",
              source.path == target.path, (source.password == nil || source.password == ""),
              !inventory.mounts.contains(where: { $0.mountPoint.hasPrefix(fixture.smbPoint + "/") })
        else { throw FixtureError.identityMismatch }
        return mount
    }

    static func fixtureSMBMount(_ fixture: FixtureDirectory, port: UInt16?, password: String?) async throws {
        guard let password, UUID(uuidString: password) != nil else { throw FixtureError.targetUnsafe }
        let target = try smbTarget(port)
        let snapshot = try await NativeInventory().capture()
        guard !snapshot.mounts.contains(where: { $0.mountPoint == fixture.smbPoint })
        else { throw FixtureError.targetUnsafe }
        let fd = try LocalPath.openDirectory(fixture.smbPoint)
        defer { close(fd) }
        guard try LocalPath.filesystemID(fd) == LocalPath.filesystemID(fixture.fd),
              LocalPath.ownedDirectory(fd, privateOnly: true), try LocalPath.isEmpty(fd)
        else { throw FixtureError.targetUnsafe }
        try fixture.begin("smb-mount")
        try await NetFSMounter.mount(url: target, point: fixture.smbPoint, account: "lazymountfixture",
                                    fixturePassword: password)
        _ = try await verifiedSMB(fixture, port: port)
        try fixture.complete()
    }

    static func fixtureSMBUnmount(_ fixture: FixtureDirectory, port: UInt16?) async throws {
        let mount = try await verifiedSMB(fixture, port: port)
        try noHandles(fixture.smbPoint)
        guard try await verifiedSMB(fixture, port: port) == mount else { throw FixtureError.identityMismatch }
        try fixture.begin("smb-unmount")
        guard unmount(fixture.smbPoint, 0) == 0 else { throw LocalPath.error() }
        let snapshot = try await NativeInventory().capture()
        guard !snapshot.mounts.contains(where: { $0.mountPoint == fixture.smbPoint })
        else { throw FixtureError.normalUnmountFailed }
        try fixture.complete()
    }

    static func fixtureSMBProbe(_ fixture: FixtureDirectory, port: UInt16?, action: FixtureAction) async throws -> [FileCheck] {
        let mount = try await verifiedSMB(fixture, port: port)
        let fd = try LocalPath.openDirectory(fixture.smbPoint)
        defer { close(fd) }
        guard try LocalPath.filesystemID(fd) == mount.filesystemID else { throw FixtureError.identityMismatch }
        let proof = openat(fd, ".lazymount-fixture-proof", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard proof >= 0 else { throw FixtureError.targetUnsafe }
        defer { close(proof) }
        let remoteProof = try FileHandle(fileDescriptor: proof).read(upToCount: 128)
        let localProof = try PrivateFiles.read("smb-proof", from: fixture.fd)
        guard let localProof, remoteProof == localProof,
              let token = UUID(uuidString: String(decoding: localProof, as: UTF8.self))
        else { throw FixtureError.targetUnsafe }
        let isSmall = action == .smbProbe || action == .smbReadback
        let isRetry = action == .smbRetry || action == .smbRetryReadback
        let write = [.smbProbe, .smbCopy, .smbRetry].contains(action)
        return [try payload(fd, size: isSmall ? 4096 : 100 * 1024 * 1024, write: write,
                            smbProof: token.uuidString + (isRetry ? "-retry" : ""))]
    }
}
