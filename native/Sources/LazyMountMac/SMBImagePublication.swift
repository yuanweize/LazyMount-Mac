import AMSMB2
import Foundation

/// NetFS remains the backing mount. The second session is used only for
/// FileRenameInformation (ReplaceIfExists = 0) and its identity checks.
struct SMBImagePublication {
    let client: SMB2Manager
    let mountPoint: String

    init(profile: SMBProfile, mountPoint: String, password: String) throws {
        guard let url = profile.url, !password.isEmpty,
              let client = SMB2Manager(url: url, credential: URLCredential(
                user: profile.account, password: password, persistence: .none))
        else { throw ProductionBackendError.authenticationUnavailable }
        client.timeout = 15
        self.client = client
        self.mountPoint = mountPoint
    }

    static func relative(_ path: String, under mount: String) throws -> String {
        let prefix = mount + "/"
        guard LocalPath.canonical(path), path.utf8.starts(with: prefix.utf8) else {
            throw ProductionBackendError.unsafeTarget
        }
        let relative = String(decoding: path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard !relative.contains("\\"), !relative.contains(":"),
              relative.split(separator: "/").allSatisfy({ !$0.hasSuffix(".") && !$0.hasSuffix(" ") }) else {
            throw ProductionBackendError.unsafeTarget
        }
        return relative
    }

    func verify(_ path: String, inode: UInt64) async throws {
        let attributes = try await client.attributesOfItem(atPath: Self.relative(path, under: mountPoint))
        guard attributes[.isDirectoryKey] as? Bool == true, inode != 0,
              (attributes[.documentIdentifierKey] as? NSNumber)?.uint64Value == inode
        else { throw ProductionBackendError.identityChanged }
    }

    func exists(_ path: String, inode: UInt64) async throws -> Bool {
        do {
            try await verify(path, inode: inode)
            return true
        } catch let error as POSIXError where error.code == .ENOENT {
            return false
        }
    }

    func rename(_ source: String, to destination: String, inode: UInt64) async throws {
        try await verify(source, inode: inode)
        try await client.moveItem(atPath: Self.relative(source, under: mountPoint),
                                  toPath: Self.relative(destination, under: mountPoint))
        try await verify(destination, inode: inode)
    }
}
