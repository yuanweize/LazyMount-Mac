import Darwin
import Foundation
import LazyMountCore

/// Called only under the production writer lease and the image/backing scope locks.
/// Never resolve the mount path again for writes, cleanup or readback.
enum ImageWriteProbe {
    static func check(_ mount: NativeMount, deadline: TimeInterval = .infinity) throws {
        try admit(deadline)
        guard mount.filesystem == "apfs", !mount.isReadOnly else { throw POSIXError(.EROFS) }
        let root = try LocalPath.openDirectory(mount.mountPoint)
        defer { close(root) }
        guard try LocalPath.filesystemID(root) == mount.filesystemID else { throw POSIXError(.ESTALE) }
        let name = ".lazymount-check-" + UUID().uuidString
        // The single-request observer may be terminated while waiting for SMB
        // or opening the volume. Once admitted, keep the lease through cleanup.
        // A timeout still invalidates the result even if the signal is ignored.
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        try admit(deadline)
        guard mkdirat(root, name, 0o700) == 0 else { throw LocalPath.error() }
        var original = stat()
        guard fstatat(root, name, &original, AT_SYMLINK_NOFOLLOW) == 0,
              original.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ESTALE) }
        let result = Result {
            let folder = openat(root, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
            guard folder >= 0 else { throw LocalPath.error() }
            defer { close(folder) }
            var bound = stat()
            guard fstat(folder, &bound) == 0, same(original, bound),
                  try LocalPath.filesystemID(folder) == mount.filesystemID else { throw POSIXError(.ESTALE) }
            try roundTrip(folder, deadline: deadline)
        }
        let cleanup = Result { try remove(root, name, original, AT_REMOVEDIR) }
        try result.get()
        try cleanup.get()
        try admit(deadline)
    }

    private static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    private static func remove(_ parent: Int32, _ name: String, _ expected: stat, _ flags: Int32) throws {
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, same(current, expected) else {
            throw POSIXError(.ESTALE)
        }
        guard unlinkat(parent, name, flags) == 0 else { throw LocalPath.error() }
    }

    // Never start another write after the caller's deadline. A syscall already in
    // the kernel can outlive it. Keep the scope locked until verified cleanup.
    private static func admit(_ deadline: TimeInterval) throws {
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw POSIXError(.ETIMEDOUT) }
    }

    private static func roundTrip(_ folder: Int32, deadline: TimeInterval) throws {
        try admit(deadline)
        let name = UUID().uuidString
        let fd = openat(folder, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LocalPath.error() }
        var file = stat()
        guard fstat(fd, &file) == 0 else {
            let error = LocalPath.error()
            close(fd)
            throw error
        }
        let bytes = Array(UUID().uuidString.utf8)
        let written = Result {
            try admit(deadline)
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard n >= 0 else { throw LocalPath.error() }
            guard n == bytes.count else { throw POSIXError(.EIO) }
            guard fsync(fd) == 0 else { throw LocalPath.error() }
        }
        let closeError = close(fd) == 0 ? nil : LocalPath.error()
        let verification = Result {
            try written.get()
            if let closeError { throw closeError }
            let reader = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard reader >= 0 else { throw LocalPath.error() }
            defer { close(reader) }
            var opened = stat()
            guard fstat(reader, &opened) == 0, same(opened, file), opened.st_size == bytes.count else {
                throw POSIXError(.ESTALE)
            }
            var data = [UInt8](repeating: 0, count: bytes.count)
            let n = data.withUnsafeMutableBytes { Darwin.read(reader, $0.baseAddress, $0.count) }
            guard n >= 0 else { throw LocalPath.error() }
            guard n == bytes.count, data == bytes else { throw POSIXError(.EIO) }
        }
        let cleanup = Result { try remove(folder, name, file, 0) }
        try verification.get()
        try cleanup.get()
    }
}
