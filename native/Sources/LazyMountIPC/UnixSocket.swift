import Darwin
import Foundation

public enum RuntimeIPCError: Error, Equatable, Sendable {
    case connection(Int32), invalidAddress, insecureDirectory, unexpectedPeer
    case invalidFrame, frameTooLarge, alreadyRunning
}

enum UnixSocket {
    static let maxFrame = 1024 * 1024

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard path.hasPrefix("/"), !bytes.contains(0), bytes.count < MemoryLayout.size(ofValue: address.sun_path)
        else { throw RuntimeIPCError.invalidAddress }
        address.sun_len = UInt8(2 + bytes.count + 1)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func apply<T>(_ address: inout sockaddr_un, _ f: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        let length = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { f($0, length) }
        }
    }

    static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RuntimeIPCError.connection(errno) }
        do { try prepare(fd) }
        catch { close(fd); throw error }
        return fd
    }

    static func prepare(_ fd: Int32) throws {
        var yes: Int32 = 1
        var deadline = timeval(tv_sec: 3, tv_usec: 0)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &deadline, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &deadline, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw RuntimeIPCError.connection(errno) }
    }

    static func validatePeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            throw RuntimeIPCError.unexpectedPeer
        }
    }

    static func privateDirectory(_ directory: URL) throws -> Int32 {
        let path = directory.path
        guard directory.isFileURL, path.hasPrefix("/"),
              path == path.withCString({ raw in
                  guard let resolved = realpath(raw, nil) else { return "" }
                  defer { free(resolved) }
                  return String(cString: resolved)
              }) else { throw RuntimeIPCError.insecureDirectory }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RuntimeIPCError.insecureDirectory }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else {
            close(fd)
            throw RuntimeIPCError.insecureDirectory
        }
        return fd
    }

    static func receive<T: Decodable>(_ type: T.Type, fd: Int32) throws -> T {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        let header = try readExactly(4, fd: fd, deadline: deadline)
        let size = header.reduce(0) { $0 * 256 + Int($1) }
        guard size > 0 else { throw RuntimeIPCError.invalidFrame }
        guard size <= maxFrame else { throw RuntimeIPCError.frameTooLarge }
        let body = try readExactly(size, fd: fd, deadline: deadline)
        return try JSONDecoder().decode(type, from: body)
    }

    private static func readExactly(_ count: Int, fd: Int32, deadline: ContinuousClock.Instant) throws -> Data {
        var bytes = Data(count: count)
        var filled = 0
        try bytes.withUnsafeMutableBytes { region in
            guard let start = region.baseAddress else { throw RuntimeIPCError.invalidFrame }
            while filled < count {
                guard .now < deadline else { throw RuntimeIPCError.connection(ETIMEDOUT) }
                let result = recv(fd, start.advanced(by: filled), count - filled, 0)
                if result > 0 { filled += result }
                else if result < 0 && errno == EINTR { continue }
                else if result < 0 { throw RuntimeIPCError.connection(errno) }
                else { throw RuntimeIPCError.invalidFrame }
            }
        }
        return bytes
    }

    static func send<T: Encodable>(_ value: T, fd: Int32) throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= maxFrame else { throw RuntimeIPCError.frameTooLarge }
        var size = UInt32(body.count).bigEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }
        data.append(body)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        try data.withUnsafeBytes { region in
            guard let start = region.baseAddress else { throw RuntimeIPCError.invalidFrame }
            var written = 0
            while written < region.count {
                guard .now < deadline else { throw RuntimeIPCError.connection(ETIMEDOUT) }
                let result = Darwin.send(fd, start.advanced(by: written), region.count - written, 0)
                if result > 0 { written += result }
                else if result < 0 && errno == EINTR { continue }
                else { throw RuntimeIPCError.connection(result == 0 ? EPIPE : errno) }
            }
        }
    }
}
