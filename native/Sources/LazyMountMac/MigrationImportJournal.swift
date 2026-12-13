import CryptoKit
import Darwin
import Foundation

public struct MigrationImportRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let preparedAt: Date
    public let originalRevision: String
    public let proposedRevision: String
    public let installations: [LegacyInstallation]
    public let appliedAt: Date?
    fileprivate let backupSHA256: String?
}

public struct MigrationImportStatus: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case unchanged, imported, conflict
    }

    public let record: MigrationImportRecord
    public let outcome: Outcome
}

public enum MigrationImportError: Error, Equatable, Sendable {
    case invalidManifest, invalidRecord, unresolvedImport
}

/// Durable preparation for an offline profile import. Runtime still owns
/// configuration's compare-and-swap and the storage authority. Recovery
/// classifies the on-disk revision without replaying or undoing an import.
public struct MigrationImportJournal: Sendable {
    private let directory: URL
    private let legacyFiles: Set<String> = [
        "Scripts/mount_manager.sh", "Scripts/mount_manager.local.sh", "Scripts/lazymount_runtime.py",
        "Library/LaunchAgents/com.example.mountmanager.plist", "Library/LaunchAgents/com.lazymount.plist"
    ]
    private static let recordName = "current.json"

    public init(directory: URL = NativeConfiguration.directory) {
        self.directory = directory
    }

    public func prepare(
        proposed: NativeConfigurationStore.Prepared,
        expectedRevision: String,
        installations: [LegacyInstallation]
    ) throws -> MigrationImportRecord {
        try validateManifest(installations)
        _ = try proposed.snapshot.configuration.requireOperational()
        guard proposed.snapshot.revision != expectedRevision else { throw MigrationImportError.invalidRecord }
        return try withJournal(create: true) { state, journal in
            let configLock = try ProductionAuthority.acquire("config.lock", in: state)
            defer { close(configLock) }
            let current = try NativeConfigurationStore(directory: directory).load()
            guard current.revision == expectedRevision else { throw SettingsError.revisionConflict }
            let previous = try readRecord(in: journal)
            if let previous, previous.appliedAt == nil {
                switch outcome(for: previous, at: current.revision) {
                case .unchanged:
                    guard previous.proposedRevision == proposed.snapshot.revision,
                          previous.installations == installations else { throw MigrationImportError.unresolvedImport }
                    _ = try backup(for: previous, in: journal)
                    return previous
                case .conflict:
                    throw MigrationImportError.unresolvedImport
                case .imported:
                    break
                }
            }
            // Re-encode recognized fields from a validated native configuration.
            // This excludes arbitrary JSON keys and never copies legacy shell,
            // plist, Rclone config, or Keychain content.
            let original = current.revision == NativeConfigurationStore.emptyRevision ?
                nil : try current.configuration.encoded()
            let record = MigrationImportRecord(id: UUID(), preparedAt: Date(), originalRevision: expectedRevision,
                                               proposedRevision: proposed.snapshot.revision, installations: installations,
                                               appliedAt: nil, backupSHA256: original.map(Self.sha256))
            if let original {
                try PrivateFiles.write(original, name: backupName(record.id), in: journal, replace: false)
                guard fsync(journal) == 0 else { throw LocalPath.error() }
            }
            let metadata = try JSONEncoder().encode(record)
            try PrivateFiles.write(metadata, name: Self.recordName, in: journal, replace: previous != nil)
            guard fsync(journal) == 0 else { throw LocalPath.error() }
            // Keep the latest verified rollback snapshot. An interruption
            // before the new pointer was synced leaves the old backup valid.
            if let previous, previous.backupSHA256 != nil,
               unlinkat(journal, backupName(previous.id), 0) == 0 { _ = fsync(journal) }
            return record
        }
    }

    /// Acknowledge the CAS only while the exact proposed configuration is
    /// present. The same lock as NativeConfigurationStore excludes a
    /// concurrent settings commit between that check and the durable receipt.
    @discardableResult
    public func markApplied(_ operation: UUID) throws -> MigrationImportRecord {
        try withJournal(create: false) { state, journal in
            guard let record = try readRecord(in: journal), record.id == operation else {
                throw MigrationImportError.invalidRecord
            }
            let configLock = try ProductionAuthority.acquire("config.lock", in: state)
            defer { close(configLock) }
            let current = try NativeConfigurationStore(directory: directory).load()
            guard outcome(for: record, at: current.revision) == .imported else {
                throw MigrationImportError.unresolvedImport
            }
            _ = try backup(for: record, in: journal)
            if record.appliedAt != nil { return record }
            let acknowledged = MigrationImportRecord(id: record.id, preparedAt: record.preparedAt,
                                                       originalRevision: record.originalRevision,
                                                       proposedRevision: record.proposedRevision,
                                                       installations: record.installations, appliedAt: Date(),
                                                       backupSHA256: record.backupSHA256)
            try PrivateFiles.write(JSONEncoder().encode(acknowledged), name: Self.recordName, in: journal, replace: true)
            guard fsync(journal) == 0 else { throw LocalPath.error() }
            return acknowledged
        }
    }

    public func reconcile() throws -> MigrationImportStatus? {
        do {
            return try withJournal(create: false) { _, journal in
                guard let record = try readRecord(in: journal) else { return nil }
                _ = try backup(for: record, in: journal)
                let revision = try NativeConfigurationStore(directory: directory).load().revision
                return MigrationImportStatus(record: record, outcome: outcome(for: record, at: revision))
            }
        } catch let error as POSIXError where error.code == .ENOENT { return nil }
    }

    /// Reads the private backup only while the matching proposal is still
    /// installed. Nil records that the native configuration did not exist.
    /// Restoring it remains an explicit Runtime operation.
    public func rollbackConfiguration(for operation: UUID) throws -> NativeConfiguration? {
        try withJournal(create: false) { _, journal in
            guard let record = try readRecord(in: journal), record.id == operation else {
                throw MigrationImportError.invalidRecord
            }
            let revision = try NativeConfigurationStore(directory: directory).load().revision
            guard outcome(for: record, at: revision) == .imported else { throw MigrationImportError.unresolvedImport }
            return try backup(for: record, in: journal)
        }
    }

    private func withJournal<T>(create: Bool, _ work: (Int32, Int32) throws -> T) throws -> T {
        let state = try PrivateFiles.directory(directory, create: create)
        defer { close(state) }
        let name = "migration-import"
        let location = directory.appendingPathComponent(name, isDirectory: true)
        let journal = try PrivateFiles.directory(location, create: create)
        defer { close(journal) }
        if create, fsync(state) != 0 { throw LocalPath.error() }
        let lock = try ProductionAuthority.acquire("migration-import.lock", in: journal)
        defer { close(lock) }
        return try work(state, journal)
    }

    private func readRecord(in directory: Int32) throws -> MigrationImportRecord? {
        guard let data = try PrivateFiles.read(Self.recordName, from: directory) else { return nil }
        guard let record = try? JSONDecoder().decode(MigrationImportRecord.self, from: data),
              record.originalRevision == NativeConfigurationStore.emptyRevision || Self.isDigest(record.originalRevision),
              Self.isDigest(record.proposedRevision), record.originalRevision != record.proposedRevision,
              (record.originalRevision == NativeConfigurationStore.emptyRevision) == (record.backupSHA256 == nil),
              record.backupSHA256.map(Self.isDigest) != false else { throw MigrationImportError.invalidRecord }
        try validateManifest(record.installations)
        return record
    }

    private func validateManifest(_ installations: [LegacyInstallation]) throws {
        guard installations.count <= 4 else { throw MigrationImportError.invalidManifest }
        for install in installations {
            guard install.generation.map({ (1...4).contains($0) }) != false,
                  install.launchAgentLabels.count <= 2,
                  install.launchAgentLabels.allSatisfy({ ["com.example.mountmanager", "com.lazymount"].contains($0) }),
                  install.files.count <= legacyFiles.count,
                  Set(install.files.map(\.relativePath)).count == install.files.count,
                  install.files.allSatisfy({ legacyFiles.contains($0.relativePath) && Self.isDigest($0.sha256) &&
                      $0.owner == getuid() && $0.mode & 0o022 == 0 }) else {
                throw MigrationImportError.invalidManifest
            }
        }
    }

    private func outcome(for record: MigrationImportRecord, at revision: String) -> MigrationImportStatus.Outcome {
        if revision == record.originalRevision { return .unchanged }
        if revision == record.proposedRevision { return .imported }
        return .conflict
    }

    private func backup(for record: MigrationImportRecord, in directory: Int32) throws -> NativeConfiguration? {
        guard let digest = record.backupSHA256 else { return nil }
        guard let data = try PrivateFiles.read(backupName(record.id), from: directory),
              Self.sha256(data) == digest else { throw MigrationImportError.invalidRecord }
        return try NativeConfiguration.decode(data)
    }

    private func backupName(_ operation: UUID) -> String { "original-" + operation.uuidString + ".json" }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
