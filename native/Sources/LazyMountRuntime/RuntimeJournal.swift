import Darwin
import Foundation
import LazyMountCore
import LazyMountIPC

struct RuntimeJournal: Codable {
    let schema = 1
    var automatic = true
    var suppressed = Set<MountID>()
    var pending = [RuntimeOperation]()
    var activity = [RuntimeActivity]()
    var recovery = [String: RecoverySchedule]()
    var freshActivation = false
    var migratedActivation = false
    var activationRevision: String?

    private enum CodingKeys: String, CodingKey { case schema, automatic, suppressed, pending, activity, recovery, freshActivation, migratedActivation, activationRevision }

    init() {}

    mutating func recordFailure(_ message: String, for id: MountID) {
        var schedule = recovery[id.rawValue] ?? RecoverySchedule()
        if ["identityChanged", "permissionDenied", "authenticationUnavailable", "keychainAuthorizationRequired",
            "offlineCheckFailed", "repairFailed", "releaseFailed", "capacityExceeded", "unsafeTarget"].contains(message) {
            schedule.recordFailure(.unknown, now: Date(), cooldown: 300, jitter: 0)
        } else {
            schedule.recordRecoveryFailure(now: Date(), transient: [
                "busy", "writesOrHandlesUnverified", "transportUnavailable", "backingStorageUnavailable",
                "relatedOperationInProgress", "evidenceExpired", "dependencyChanged"
            ].contains(message))
        }
        recovery[id.rawValue] = schedule
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .schema) == schema else {
            throw RuntimeJournalError.invalid
        }
        automatic = try values.decode(Bool.self, forKey: .automatic)
        suppressed = try values.decode(Set<MountID>.self, forKey: .suppressed)
        pending = try values.decode([RuntimeOperation].self, forKey: .pending)
        activity = try values.decode([RuntimeActivity].self, forKey: .activity)
        recovery = try values.decodeIfPresent([String: RecoverySchedule].self, forKey: .recovery) ?? [:]
        freshActivation = try values.decodeIfPresent(Bool.self, forKey: .freshActivation) ?? false
        migratedActivation = try values.decodeIfPresent(Bool.self, forKey: .migratedActivation) ?? false
        activationRevision = try values.decodeIfPresent(String.self, forKey: .activationRevision)
    }
}

enum RuntimeJournalError: Error { case invalid, io }

struct RuntimeJournalFile: Sendable {
    let directory: URL

    func load() throws -> RuntimeJournal {
        let dir = try openDirectory()
        defer { close(dir) }
        let fd = openat(dir, "runtime-state.json", O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 && errno == ENOENT { return RuntimeJournal() }
        guard fd >= 0 else { throw RuntimeJournalError.io }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_size <= 256 * 1024 else { throw RuntimeJournalError.invalid }
        let file = FileHandle(fileDescriptor: fd)
        guard let bytes = try file.read(upToCount: 256 * 1024 + 1), bytes.count <= 256 * 1024 else {
            throw RuntimeJournalError.invalid
        }
        return try JSONDecoder().decode(RuntimeJournal.self, from: bytes)
    }

    func save(_ journal: RuntimeJournal) throws {
        let dir = try openDirectory()
        defer { close(dir) }
        let name = "runtime-\(UUID().uuidString).tmp"
        let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw RuntimeJournalError.io }
        defer { close(fd); unlinkat(dir, name, 0) }
        let data = try JSONEncoder().encode(journal)
        guard data.count <= 256 * 1024 else { throw RuntimeJournalError.invalid }
        try FileHandle(fileDescriptor: fd).write(contentsOf: data)
        guard fsync(fd) == 0, renameat(dir, name, dir, "runtime-state.json") == 0 else {
            throw RuntimeJournalError.io
        }
        guard fsync(dir) == 0 else { throw RuntimeJournalError.io }
    }

    private func openDirectory() throws -> Int32 {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw RuntimeJournalError.io }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(dir)
            throw RuntimeJournalError.invalid
        }
        return dir
    }
}
