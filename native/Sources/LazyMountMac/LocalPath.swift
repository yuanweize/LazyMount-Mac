import Darwin
import Foundation
import LazyMountCore

enum LocalPath {
    static func canonical(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." }
    }

    /// Walk using directory descriptors. The final descriptor binds both the
    /// inspection and the filesystem ID check to the same opened directory.
    static func openDirectory(_ path: String) throws -> Int32 {
        guard canonical(path) else { throw POSIXError(.EINVAL) }
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw error() }
        for part in path.split(separator: "/") {
            let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = error()
            close(fd)
            guard next >= 0 else { throw failure }
            fd = next
        }
        return fd
    }

    static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    static func filesystemID(_ fd: Int32) throws -> FilesystemID {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { throw error() }
        return FilesystemID(info.f_fsid.val.0, info.f_fsid.val.1)
    }

    static func volumeCapacity(_ fd: Int32) throws -> VolumeCapacity? {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { throw error() }
        let total = UInt64(info.f_bsize).multipliedReportingOverflow(by: info.f_blocks)
        let available = UInt64(info.f_bsize).multipliedReportingOverflow(by: info.f_bavail)
        guard !total.overflow, !available.overflow, available.partialValue <= total.partialValue,
              total.partialValue > 0 else { return nil }
        return VolumeCapacity(totalBytes: total.partialValue, availableBytes: available.partialValue)
    }

    static func ownedDirectory(_ fd: Int32, privateOnly: Bool = false) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == getuid()
            && info.st_mode & (privateOnly ? 0o077 : 0o022) == 0
    }

    static func isEmpty(_ fd: Int32) throws -> Bool {
        let copy = dup(fd)
        guard copy >= 0 else { throw error() }
        guard let directory = fdopendir(copy) else {
            let error = error()
            close(copy)
            throw error
        }
        defer { closedir(directory) }
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                if errno != 0 { throw error() }
                return true
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." { return false }
        }
    }

    static func failure(_ error: Error) -> FailureKind {
        guard let code = (error as? POSIXError)?.code else { return .unknown }
        switch code {
        case .EACCES, .EPERM, .EROFS: return .permission
        case .ENOSPC, .EDQUOT: return .capacity
        case .ENOTSUP: return .syncUnsupported
        case .EBUSY: return .busy
        case .ETIMEDOUT: return .timeout
        case .EINVAL: return .invalidArgument
        case .EIO: return .io
        case .ESTALE: return .staleHandle
        case .ENOTCONN, .EHOSTUNREACH, .ENETUNREACH, .ECONNREFUSED: return .transport
        default: return .unknown
        }
    }
}
