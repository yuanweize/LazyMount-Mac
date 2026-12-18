import Darwin
import Foundation

public enum ProductionBackendError: String, Codable, Error, Sendable {
    case writerBusy, unauthorized, configurationChanged, unsupported, unsafeTarget
    case identityChanged, dependencyChanged, busy, pendingWrites, unsuccessful
    case operationRecoveryRequired, invalidReply, authenticationUnavailable, keychainAuthorizationRequired
    case transportUnavailable, permissionDenied, capacityExceeded, offlineCheckFailed, repairFailed, ordinaryReleaseFailed, releaseFailed
}

struct WriterProof: Codable, Equatable, Sendable {
    let owner: pid_t
    let token: UUID
    let disposable: Bool
}

/// Holds the native writer lease and the legacy service's actual flock. A
/// mutation worker inherits the same kernel lock through a private descriptor.
public final class ProductionAuthority: @unchecked Sendable {
    public let directory: URL
    let writerProof: WriterProof
    let legacyDescriptor: Int32
    private let nativeDescriptor: Int32
    private let stateDescriptor: Int32

    public convenience init(directory: URL = NativeConfiguration.directory) throws {
        try self.init(directory: directory, disposable: false)
    }

    #if DEBUG
    public convenience init(disposableDirectory directory: URL) throws {
        try self.init(directory: directory, disposable: true)
    }
    #endif

    private init(directory: URL, disposable: Bool) throws {
        self.directory = directory
        let legacyPath = try Self.lockDirectory(state: directory, disposable: disposable)
        let legacy = try PrivateFiles.directory(legacyPath, create: !disposable)
        defer { close(legacy) }
        let lock = try Self.acquire("service.lock", in: legacy)
        var legacyOwned = false
        defer { if !legacyOwned { close(lock) } }
        let state = try PrivateFiles.directory(directory, create: true)
        var stateOwned = false
        defer { if !stateOwned { close(state) } }
        let native = try Self.acquire("production.lock", in: state)
        var nativeOwned = false
        defer { if !nativeOwned { close(native) } }
        if try FileManager.default.contentsOfDirectory(atPath: directory.path).contains(where: SMBPreflightLocation.isMarker) {
            throw ProductionBackendError.operationRecoveryRequired
        }

        let proof = WriterProof(owner: getpid(), token: UUID(), disposable: disposable)
        try PrivateFiles.write(JSONEncoder().encode(proof), name: "production-owner.json", in: state, replace: true)
        writerProof = proof
        legacyDescriptor = lock
        nativeDescriptor = native
        stateDescriptor = state
        legacyOwned = true
        stateOwned = true
        nativeOwned = true
    }

    deinit {
        unlinkat(stateDescriptor, "production-owner.json", 0)
        close(nativeDescriptor)
        close(stateDescriptor)
        close(legacyDescriptor)
    }

    static var legacyDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/LazyMount", isDirectory: true)
    }

    static func acquire(_ name: String, in directory: Int32) throws -> Int32 {
        let descriptor = openat(directory, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw LocalPath.error() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_nlink == 1 else {
            close(descriptor)
            throw ProductionBackendError.unauthorized
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ProductionBackendError.writerBusy
        }
        return descriptor
    }

    static func disposablePath(_ directory: URL) -> Bool {
        #if DEBUG
        directory.deletingLastPathComponent().path == "/private/tmp" &&
            directory.lastPathComponent.hasPrefix("lazymount-production-fixture-")
        #else
        false
        #endif
    }

    private static func lockDirectory(state: URL, disposable: Bool) throws -> URL {
        if !disposable { return legacyDirectory }
        guard disposablePath(state) else { throw ProductionBackendError.unauthorized }
        return state
    }

    static func verify(_ proof: WriterProof, state: Int32, location: URL) throws {
        guard getppid() == proof.owner,
              let data = try PrivateFiles.read("production-owner.json", from: state),
              try JSONDecoder().decode(WriterProof.self, from: data) == proof
        else { throw ProductionBackendError.unauthorized }

        let legacyPath = try lockDirectory(state: location, disposable: proof.disposable)
        let legacy = try PrivateFiles.directory(legacyPath, create: false)
        defer { close(legacy) }
        let expected = openat(legacy, "service.lock", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard expected >= 0 else { throw ProductionBackendError.unauthorized }
        defer { close(expected) }
        var lhs = stat(), rhs = stat()
        guard fstat(expected, &lhs) == 0, fstat(STDERR_FILENO, &rhs) == 0,
              lhs.st_ino == rhs.st_ino, lhs.st_dev == rhs.st_dev,
              rhs.st_uid == getuid(), rhs.st_mode & S_IFMT == S_IFREG, rhs.st_nlink == 1,
              // LOCK_EX succeeds on the inherited shared file description.
              flock(STDERR_FILENO, LOCK_EX | LOCK_NB) == 0
        else { throw ProductionBackendError.unauthorized }
        // A runtime ownership file alone is insufficient. Verify the separate
        // native lease still belongs to the calling runtime.
        let native = openat(state, "production.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard native >= 0 else { throw ProductionBackendError.unauthorized }
        defer { close(native) }
        guard flock(native, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK
        else { throw ProductionBackendError.unauthorized }
    }
}
