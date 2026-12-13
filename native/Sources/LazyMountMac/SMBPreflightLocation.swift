import Darwin
import Foundation
import LazyMountCore

/// NetAuth checks the mountpoint's macOS privacy class independently of
/// Keychain access. Keep the durable intent private and mount into an
/// exclusively created directory under the system temporary directory.
struct SMBPreflightLocation {
    let path: String
    private let root: String
    private let rootFD: Int32
    private let marker: String

    static func prepare(id: MountID, revision: String, state: Int32) throws -> Self {
        let legacyMarker = "smb-credential-\(id.rawValue).preflight"
        let marker = legacyMarker + ".json"
        for name in [legacyMarker, marker] {
            var info = stat()
            guard fstatat(state, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw ProductionBackendError.operationRecoveryRequired
            }
        }
        var template = Array("/private/tmp/lazymount-smb-session.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else { throw LocalPath.error() }
        let root = String(cString: created)
        let path = root + "/volume"
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            let error = LocalPath.error()
            _ = rmdir(root)
            throw error
        }
        var success = false
        defer {
            if !success {
                _ = unlinkat(rootFD, "volume", AT_REMOVEDIR)
                close(rootFD)
                _ = rmdir(root)
            }
        }
        guard LocalPath.ownedDirectory(rootFD, privateOnly: true), mkdirat(rootFD, "volume", 0o700) == 0 else {
            throw ProductionBackendError.unsafeTarget
        }
        let intent = Intent(path: path, revision: revision)
        try PrivateFiles.write(JSONEncoder().encode(intent), name: marker, in: state, replace: false)
        guard fsync(state) == 0 else { throw LocalPath.error() }
        success = true
        return Self(path: path, root: root, rootFD: rootFD, marker: marker)
    }

    func verifyEmpty() throws {
        let fd = try LocalPath.openDirectory(path)
        defer { close(fd) }
        guard LocalPath.ownedDirectory(fd, privateOnly: true), try LocalPath.isEmpty(fd),
              try LocalPath.filesystemID(fd) == LocalPath.filesystemID(rootFD) else {
            throw ProductionBackendError.unsafeTarget
        }
        var byName = stat()
        var actual = stat()
        guard fstatat(rootFD, "volume", &byName, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(fd, &actual) == 0, byName.st_dev == actual.st_dev, byName.st_ino == actual.st_ino else {
            throw ProductionBackendError.identityChanged
        }
    }

    func finish(state: Int32) throws {
        try verifyEmpty()
        guard unlinkat(rootFD, "volume", AT_REMOVEDIR) == 0, rmdir(root) == 0,
              unlinkat(state, marker, 0) == 0, fsync(state) == 0 else {
            throw ProductionBackendError.operationRecoveryRequired
        }
    }

    func closeRoot() { close(rootFD) }

    static func isMarker(_ name: String) -> Bool {
        name.hasPrefix("smb-credential-") &&
            (name.hasSuffix(".preflight") || name.hasSuffix(".preflight.json"))
    }

    private struct Intent: Codable {
        let path: String
        let revision: String
    }
}
