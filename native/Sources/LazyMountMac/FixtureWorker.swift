import Foundation
import Darwin
import CryptoKit
import LazyMountCore

enum FixtureAction: String, Codable, Sendable {
    case create, mount, inspect, write, readback, mixed, eject, permission, capacity
    case smbMount, smbUnmount, smbProbe, smbReadback, smbCopy, smbCopyReadback, smbRetry, smbRetryReadback
}

struct FixtureRequest: Codable, Sendable {
    let root: String
    let token: UUID
    let action: FixtureAction
    var port: UInt16?
    var smbPassword: String?
    var expectedFilesystemID: FilesystemID?
}

struct FileCheck: Codable, Equatable, Sendable {
    let size: Int
    let sha256: String
}

struct FixtureResult: Codable, Sendable {
    let operation: FixtureAction
    let elapsedSeconds: Double
    let backend: String?
    let observation: Observation?
    let files: [FileCheck]?
    let error: String?
}

enum FixtureError: String, Error {
    case invalidRoot, invalidImage, spaceBudget, pendingOperation, identityMismatch, busy
    case targetUnsafe, malformedResult, dataMismatch, normalUnmountFailed, smbFailed
}

enum FixtureWorker {
    static func run(_ request: FixtureRequest) async -> FixtureResult {
        let start = ContinuousClock.now
        var backend: String?
        var observation: Observation?
        var files: [FileCheck]?
        var failure: String?
        do {
            let fixture = try FixtureDirectory(request)
            defer { fixture.close() }
            switch request.action {
            case .create:
                backend = try create(fixture)
            case .mount:
                backend = try await mount(fixture)
                observation = await inspect(fixture)
            case .inspect:
                observation = await inspect(fixture)
            case .write, .readback:
                files = try await payloads(fixture, write: request.action == .write)
            case .mixed:
                files = try await mixed(fixture)
            case .permission, .capacity:
                try await negativeIO(fixture, permission: request.action == .permission)
            case .eject:
                backend = try await eject(fixture, expectedID: request.expectedFilesystemID)
                observation = await inspect(fixture)
            case .smbMount:
                try await fixtureSMBMount(fixture, port: request.port, password: request.smbPassword)
                backend = "NetFS"
            case .smbUnmount:
                try await fixtureSMBUnmount(fixture, port: request.port)
                backend = "NetFS"
            case .smbProbe, .smbReadback, .smbCopy, .smbCopyReadback, .smbRetry, .smbRetryReadback:
                files = try await fixtureSMBProbe(fixture, port: request.port, action: request.action)
                backend = "NetFS"
            }
        } catch {
            if let error = error as? FixtureError { failure = error.rawValue }
            else if let error = error as? POSIXError { failure = "posix-\(error.code.rawValue)" }
            else if let error = error as? NetFSError { failure = "netfs-\(error.status)" }
            else { failure = String(describing: type(of: error)) }
        }
        let duration = start.duration(to: .now).components
        return FixtureResult(operation: request.action,
                             elapsedSeconds: Double(duration.seconds) + Double(duration.attoseconds) / 1e18,
                             backend: backend, observation: observation, files: files, error: failure)
    }

    private static func create(_ fixture: FixtureDirectory) throws -> String {
        guard !FileManager.default.fileExists(atPath: fixture.image), fixture.pin() == nil
        else { throw FixtureError.invalidImage }
        var disk = statfs()
        guard fstatfs(fixture.fd, &disk) == 0,
              UInt64(disk.f_bsize) * disk.f_bavail > 4 * 1024 * 1024 * 1024
        else { throw FixtureError.spaceBudget }
        return try fixture.journal("create") {
            _ = try DiskImages.plist(DiskImages.diskutil, ["image", "create", "--plist", "blank",
                "--size", "3g", "--fs", "APFS", "--volumeName", "LazyMountFixture", fixture.image])
            try fixture.requireLocalImage()
            try DiskImages.attachOffline(fixture.image)
            guard let disk = try DiskImages.identity(path: fixture.image, pin: nil), disk.mountPoint == nil
            else { throw FixtureError.identityMismatch }
            try Data(disk.uuid.uuidString.utf8).write(to: fixture.root.appendingPathComponent("volume-uuid"),
                                                     options: .withoutOverwriting)
            guard try DiskImages.identity(path: fixture.image, pin: disk.uuid) == disk else {
                throw FixtureError.identityMismatch
            }
            try DiskImages.check(["eject", disk.wholeDisk])
            guard try DiskImages.attached(fixture.image) == nil else { throw FixtureError.identityMismatch }
            return disk.backend
        }
    }

    private static func mount(_ fixture: FixtureDirectory) async throws -> String {
        try fixture.requireLocalImage()
        guard let pin = fixture.pin(), try DiskImages.attached(fixture.image) == nil,
              try await cleanPoint(fixture.point) else { throw FixtureError.targetUnsafe }
        try fixture.begin("mount")
        try DiskImages.attachOffline(fixture.image)
        guard let disk = try DiskImages.identity(path: fixture.image, pin: pin), disk.mountPoint == nil,
              try await cleanPoint(fixture.point),
              try DiskImages.identity(path: fixture.image, pin: pin) == disk
        else { throw FixtureError.identityMismatch }
        try DiskImages.check(["mount", "-mountPoint", fixture.point, disk.volume])
        _ = try await verifiedMount(fixture)
        try fixture.complete()
        return disk.backend
    }

    private static func cleanPoint(_ path: String) async throws -> Bool {
        let inventory = try await NativeInventory().capture()
        guard !inventory.mounts.contains(where: { $0.mountPoint == path || $0.mountPoint.hasPrefix(path + "/") })
        else { return false }
        let fd = try LocalPath.openDirectory(path)
        defer { Darwin.close(fd) }
        return try LocalPath.ownedDirectory(fd, privateOnly: true) && LocalPath.isEmpty(fd)
    }

    private static func inspect(_ fixture: FixtureDirectory) async -> Observation {
        do {
            if try DiskImages.attached(fixture.image) == nil, try await cleanPoint(fixture.point) {
                return Observation(presence: .absent, handles: .idle, dirtyWrites: .idle)
            }
            let (identity, mount) = try await verifiedMount(fixture)
            let handles: Activity = (try? noHandles(fixture.point)) == nil ? .unknown : .idle
            return Observation(presence: .mounted, filesystem: mount.filesystem, source: mount.source,
                               uuid: identity.uuid, verifiedImageIdentity: fixture.image,
                               handles: handles, dirtyWrites: .idle,
                               filesystemID: mount.filesystemID)
        } catch {
            return Observation(presence: .unknown, failure: .identityMismatch)
        }
    }

    private static func verifiedMount(_ fixture: FixtureDirectory) async throws -> (DiskIdentity, NativeMount) {
        try fixture.requireLocalImage()
        guard let pin = fixture.pin(), let disk = try DiskImages.identity(path: fixture.image, pin: pin),
              disk.mountPoint == fixture.point else { throw FixtureError.identityMismatch }
        let inventory = try await NativeInventory().capture()
        let rows = inventory.mounts.filter { $0.mountPoint == fixture.point }
        guard rows.count == 1, let row = rows.first, row.filesystem == "apfs", row.isLocal,
              row.source == "/dev/" + disk.volume,
              !inventory.mounts.contains(where: { $0.mountPoint.hasPrefix(fixture.point + "/") })
        else { throw FixtureError.identityMismatch }
        return (disk, row)
    }

    static func noHandles(_ point: String) throws {
        let handles = try ToolProcess.run("/usr/sbin/lsof", ["-nP", "+f", "--", point], captureErrors: true)
        guard handles.status == 1, handles.stdout.isEmpty, handles.stderr.isEmpty else { throw FixtureError.busy }
    }

    private static func eject(_ fixture: FixtureDirectory, expectedID: FilesystemID?) async throws -> String {
        let (disk, mount) = try await verifiedMount(fixture)
        try noHandles(fixture.point)
        guard mount.filesystemID == expectedID else { throw FixtureError.identityMismatch }
        let (nowDisk, nowMount) = try await verifiedMount(fixture)
        guard disk == nowDisk, mount == nowMount else { throw FixtureError.identityMismatch }
        try noHandles(fixture.point)
        try fixture.begin("eject")
        // The normal kernel eject handles filesystem sync and refuses a busy disk.
        try DiskImages.check(["eject", disk.wholeDisk])
        guard try DiskImages.attached(fixture.image) == nil, try await cleanPoint(fixture.point)
        else { throw FixtureError.normalUnmountFailed }
        try fixture.complete()
        return disk.backend
    }

    private static func payloads(_ fixture: FixtureDirectory, write: Bool) async throws -> [FileCheck] {
        let (_, mount) = try await verifiedMount(fixture)
        let root = try LocalPath.openDirectory(fixture.point)
        defer { Darwin.close(root) }
        guard try LocalPath.filesystemID(root) == mount.filesystemID, !mount.isReadOnly
        else { throw FixtureError.identityMismatch }
        return try [4096, 100 * 1024 * 1024, 1024 * 1024 * 1024].map {
            try payload(root, size: $0, write: write)
        }
    }

    private static func mixed(_ fixture: FixtureDirectory) async throws -> [FileCheck] {
        let (_, mount) = try await verifiedMount(fixture)
        let root = try LocalPath.openDirectory(fixture.point)
        defer { Darwin.close(root) }
        guard try LocalPath.filesystemID(root) == mount.filesystemID, !mount.isReadOnly
        else { throw FixtureError.identityMismatch }
        return try await withThrowingTaskGroup(of: [FileCheck].self) { group in
            for lane in 0..<4 {
                group.addTask {
                    try (1...16).map { try payload(root, size: $0 * 8 + lane, write: true) }
                }
            }
            var files = [FileCheck]()
            for try await completed in group { files += completed }
            return files.sorted { $0.size < $1.size }
        }
    }

    private static func negativeIO(_ fixture: FixtureDirectory, permission: Bool) async throws {
        let (_, mount) = try await verifiedMount(fixture)
        let fd = try LocalPath.openDirectory(fixture.point)
        defer { Darwin.close(fd) }
        guard getuid() != 0, try LocalPath.filesystemID(fd) == mount.filesystemID
        else { throw FixtureError.identityMismatch }
        let name = UUID().uuidString
        if permission {
            guard mkdirat(fd, name, 0o500) == 0 else { throw LocalPath.error() }
            defer { unlinkat(fd, name, AT_REMOVEDIR) }
            let restricted = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard restricted >= 0 else { throw LocalPath.error() }
            defer { Darwin.close(restricted) }
            let write = openat(restricted, "denied", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if write >= 0 {
                Darwin.close(write)
                unlinkat(restricted, "denied", 0)
                throw FixtureError.dataMismatch
            }
            guard errno == EACCES else { throw LocalPath.error() }
        } else {
            let allocation = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard allocation >= 0 else { throw LocalPath.error() }
            defer { Darwin.close(allocation); unlinkat(fd, name, 0) }
            // Ask the 3 GiB image for an all-or-nothing 4 GiB allocation.
            var request = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                   fst_offset: 0, fst_length: 4 * 1024 * 1024 * 1024, fst_bytesalloc: 0)
            let status = withUnsafeMutablePointer(to: &request) {
                fcntl(allocation, F_PREALLOCATE, $0)
            }
            guard status == -1, errno == ENOSPC, request.fst_bytesalloc == 0 else {
                throw FixtureError.dataMismatch
            }
        }
    }

    static func payload(_ directory: Int32, size: Int, write: Bool, smbProof: String? = nil,
                        sandboxedSMB: Bool = false) throws -> FileCheck {
        let name = "fixture-\(size)" + (smbProof.map { "-\($0)" } ?? "") + ".bin"
        var expected: SHA256.Digest?
        if write {
            let staging = smbProof == nil ? UUID().uuidString + ".tmp" : name
            let fd = openat(directory, staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw LocalPath.error() }
            defer {
                Darwin.close(fd)
                if smbProof == nil { unlinkat(directory, staging, 0) }
            }
            let file = FileHandle(fileDescriptor: fd)
            let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
            defer { try? random.close() }
            var hash = SHA256()
            var remaining = size
            while remaining > 0 {
                let count = min(remaining, 1024 * 1024)
                try autoreleasepool {
                    guard let block = try random.read(upToCount: count), block.count == count
                    else { throw FixtureError.dataMismatch }
                    hash.update(data: block)
                    try file.write(contentsOf: block)
                }
                remaining -= count
            }
            guard fsync(fd) == 0 else { throw LocalPath.error() }
            if sandboxedSMB {
                // Both names are confined to the exclusive workload directory.
                guard renameat(directory, staging, directory, name) == 0 else { throw LocalPath.error() }
            } else if smbProof == nil {
                guard fchmod(fd, 0o640) == 0, fsync(fd) == 0,
                      renameatx_np(directory, staging, directory, name, UInt32(RENAME_EXCL)) == 0
                else { throw LocalPath.error() }
            }
            expected = hash.finalize()
        }
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw LocalPath.error() }
        defer { Darwin.close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_size == size, metadata.st_mode & S_IFMT == S_IFREG
        else { throw FixtureError.dataMismatch }
        let file = FileHandle(fileDescriptor: fd)
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty else { return false }
            hash.update(data: block)
            return true
        }) {}
        let digest = hash.finalize()
        if let expected, digest != expected { throw FixtureError.dataMismatch }
        return FileCheck(size: size, sha256: digest.map { String(format: "%02x", $0) }.joined())
    }
}

struct FixtureDirectory {
    let root: URL
    let fd: Int32
    let lock: Int32
    var image: String { root.appendingPathComponent("fixture.sparsebundle").path }
    var point: String { root.appendingPathComponent("apfs").path }
    var smbPoint: String { root.appendingPathComponent("smb").path }
    var journalPath: URL { root.appendingPathComponent("operation.pending") }

    init(_ request: FixtureRequest) throws {
        root = URL(fileURLWithPath: request.root, isDirectory: true)
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("lazymount-fixture.") else { throw FixtureError.invalidRoot }
        fd = try LocalPath.openDirectory(request.root)
        do {
            guard LocalPath.ownedDirectory(fd, privateOnly: true) else { throw FixtureError.invalidRoot }
            let marker = openat(fd, "fixture-token", O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard marker >= 0 else { throw FixtureError.invalidRoot }
            defer { Darwin.close(marker) }
            let data = try FileHandle(fileDescriptor: marker).read(upToCount: 37)
            guard data == Data(request.token.uuidString.utf8) else { throw FixtureError.invalidRoot }
            let candidate = openat(fd, "fixture.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard candidate >= 0 else { throw FixtureError.invalidRoot }
            guard flock(candidate, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(candidate)
                throw FixtureError.busy
            }
            lock = candidate
        } catch {
            Darwin.close(fd)
            throw error
        }
        if request.action != .inspect, FileManager.default.fileExists(atPath: journalPath.path) {
            close()
            throw FixtureError.pendingOperation
        }
    }

    func close() { Darwin.close(lock); Darwin.close(fd) }

    func pin() -> UUID? {
        guard let pin = try? String(contentsOf: root.appendingPathComponent("volume-uuid"), encoding: .utf8)
        else { return nil }
        return UUID(uuidString: pin)
    }

    func requireLocalImage() throws {
        let imageFD = try LocalPath.openDirectory(image)
        defer { Darwin.close(imageFD) }
        guard LocalPath.ownedDirectory(imageFD), try LocalPath.filesystemID(imageFD) == LocalPath.filesystemID(fd)
        else { throw FixtureError.invalidImage }
    }

    func begin(_ action: String) throws {
        let journal = openat(fd, "operation.pending", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard journal >= 0 else { throw FixtureError.pendingOperation }
        defer { Darwin.close(journal) }
        try FileHandle(fileDescriptor: journal).write(contentsOf: Data(action.utf8))
        guard fsync(journal) == 0 else { throw LocalPath.error() }
    }

    func complete() throws {
        guard unlinkat(fd, "operation.pending", 0) == 0 else { throw LocalPath.error() }
    }

    func journal<T>(_ action: String, _ operation: () throws -> T) throws -> T {
        try begin(action)
        let value = try operation()
        try complete()
        return value
    }
}
