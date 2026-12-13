import Darwin
import Foundation
import LazyMountMac

public struct RuntimeClient: Sendable {
    private let directory: URL

    public init(directory: URL = NativeConfiguration.directory) {
        self.directory = directory
    }

    public func request(_ request: RuntimeRequest) async throws -> RuntimeResponse {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try exchange(request) })
            }
        }
    }

    private func exchange(_ request: RuntimeRequest) throws -> RuntimeResponse {
        let directoryFD = try UnixSocket.privateDirectory(directory)
        defer { close(directoryFD) }
        var metadata = stat()
        guard fstatat(directoryFD, "runtime.sock", &metadata, AT_SYMLINK_NOFOLLOW) == 0
        else { throw RuntimeIPCError.connection(errno) }
        guard metadata.st_uid == geteuid(), metadata.st_mode & S_IFMT == S_IFSOCK,
              metadata.st_mode & 0o077 == 0 else { throw RuntimeIPCError.insecureDirectory }
        var address = try UnixSocket.address(directory.appendingPathComponent("runtime.sock").path)
        let fd = try UnixSocket.open()
        defer { close(fd) }
        guard UnixSocket.apply(&address, { connect(fd, $0, $1) }) == 0
        else { throw RuntimeIPCError.connection(errno) }
        try UnixSocket.validatePeer(fd)
        try UnixSocket.send(RuntimeEnvelope(request), fd: fd)
        return try UnixSocket.receive(RuntimeResponse.self, fd: fd)
    }
}

/// One short request per connection. Socket mode, private directory, connected
/// peer UID, and a lifetime lock are independent controls.
public final class RuntimeServer: Sendable {
    private let source: any DispatchSourceRead

    public init(directory: URL = NativeConfiguration.directory,
                handler: @escaping @Sendable (RuntimeRequest) async -> RuntimeResponse) throws {
        let directoryFD = try UnixSocket.privateDirectory(directory)
        let socketLock = openat(directoryFD, "runtime-socket.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard socketLock >= 0 else {
            let code = errno
            close(directoryFD)
            throw RuntimeIPCError.connection(code)
        }
        var lockStat = stat()
        guard fstat(socketLock, &lockStat) == 0, lockStat.st_uid == geteuid(),
              lockStat.st_mode & S_IFMT == S_IFREG, lockStat.st_mode & 0o077 == 0,
              lockStat.st_nlink == 1, flock(socketLock, LOCK_EX | LOCK_NB) == 0 else {
            close(socketLock); close(directoryFD)
            throw RuntimeIPCError.alreadyRunning
        }
        let listener: Int32
        do {
            listener = try Self.listener(directory, directoryFD: directoryFD)
        } catch {
            close(socketLock); close(directoryFD)
            throw error
        }

        let capacity = DispatchSemaphore(value: 8)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener,
                                                  queue: DispatchQueue(label: "org.lazymount.runtime.socket"))
        self.source = source
        source.setEventHandler {
            while true {
                let fd = accept(listener, nil, nil)
                guard fd >= 0 else {
                    if errno == EINTR { continue }
                    return
                }
                guard capacity.wait(timeout: .now()) == .success else { close(fd); continue }
                DispatchQueue.global(qos: .utility).async {
                    do {
                        guard fcntl(fd, F_SETFL, 0) == 0 else { throw RuntimeIPCError.connection(errno) }
                        try UnixSocket.prepare(fd)
                        try UnixSocket.validatePeer(fd)
                        let envelope = try UnixSocket.receive(RuntimeEnvelope.self, fd: fd)
                        guard envelope.protocolVersion == 1 else { throw RuntimeIPCError.invalidFrame }
                        Task {
                            let response = await handler(envelope.request)
                            // Socket writes are deadline bounded and stay off the cooperative executor.
                            DispatchQueue.global(qos: .utility).async {
                                defer { close(fd); capacity.signal() }
                                try? UnixSocket.send(response, fd: fd)
                            }
                        }
                    } catch { close(fd); capacity.signal() }
                }
            }
        }
        source.setCancelHandler {
            close(listener)
            unlinkat(directoryFD, "runtime.sock", 0)
            close(socketLock)
            close(directoryFD)
        }
        source.activate()
    }

    deinit { source.cancel() }

    public func stop() { source.cancel() }

    private static func listener(_ directory: URL, directoryFD: Int32) throws -> Int32 {
        var address = try UnixSocket.address(directory.appendingPathComponent("runtime.sock").path)
        var old = stat()
        if fstatat(directoryFD, "runtime.sock", &old, AT_SYMLINK_NOFOLLOW) == 0 {
            guard old.st_mode & S_IFMT == S_IFSOCK, old.st_uid == geteuid(),
                  unlinkat(directoryFD, "runtime.sock", 0) == 0 else { throw RuntimeIPCError.insecureDirectory }
        } else if errno != ENOENT { throw RuntimeIPCError.connection(errno) }
        let fd = try UnixSocket.open()
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              UnixSocket.apply(&address, { bind(fd, $0, $1) }) == 0 else {
            let code = errno
            close(fd)
            throw RuntimeIPCError.connection(code)
        }
        guard fchmodat(directoryFD, "runtime.sock", 0o600, 0) == 0, listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlinkat(directoryFD, "runtime.sock", 0)
            throw RuntimeIPCError.connection(code)
        }
        return fd
    }
}
