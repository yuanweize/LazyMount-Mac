import Foundation
import Darwin
import CryptoKit
import LazyMountCore

public struct NativeConfiguration: Codable, Sendable {
    public let schemaVersion: Int
    public let mounts: [MountSpec]
    public let rcloneEndpoints: [String: RcloneEndpoint]?
    public let profiles: [String: StorageProfile]?

    public init(mounts: [MountSpec], rcloneEndpoints: [String: RcloneEndpoint]? = nil,
                profiles: [String: StorageProfile]? = nil) {
        schemaVersion = profiles == nil ? 1 : 2
        self.mounts = mounts
        self.rcloneEndpoints = rcloneEndpoints
        self.profiles = profiles
    }

    public func profile(for id: MountID) -> StorageProfile? {
        profiles?[id.rawValue]
    }

    @discardableResult
    public func requireOperational() throws -> Topology {
        guard schemaVersion == 2, profiles != nil else { throw SettingsError.migrationRequired }
        return try topology()
    }

    public func topology() throws -> Topology {
        guard mounts.count <= 128,
              (schemaVersion == 1 && profiles == nil) || (schemaVersion == 2 && profiles != nil)
        else { throw SettingsError.invalidSchema }
        for mount in mounts {
            guard LocalPath.canonical(mount.mountPoint), let source = mount.expectedSource,
                  source.utf8.count <= 4096,
                  source.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
            else { throw SettingsError.invalidIdentity }
            if mount.backend == .apfsImage {
                guard LocalPath.canonical(source), source != mount.mountPoint,
                      !source.hasPrefix(mount.mountPoint + "/") else { throw SettingsError.invalidIdentity }
            }
            if mount.backend == .smb {
                guard let parsed = URLComponents(string: "smb:" + source), let host = parsed.host, !host.isEmpty,
                      parsed.password == nil || parsed.password == "", parsed.query == nil, parsed.fragment == nil,
                      parsed.path.split(separator: "/").count == 1 else { throw SettingsError.invalidIdentity }
            }
        }
        let topology = try Topology(mounts)
        for mount in mounts where mount.backend == .apfsImage {
            guard !topology.ancestors(of: mount.id).contains(where: { topology.mounts[$0]?.backend == .rclone })
            else { throw SettingsError.invalidIdentity }
        }
        for (id, endpoint) in rcloneEndpoints ?? [:] {
            guard topology.mounts[MountID(id)]?.backend == .rclone, endpoint.valid,
                  ConfigurationValue.validText(endpoint.keychainAccount, maxBytes: 128)
            else { throw SettingsError.invalidIdentity }
        }
        if let profiles {
            guard Set(profiles.keys) == Set(mounts.map(\.id.rawValue)) else { throw SettingsError.invalidIdentity }
            var imagePaths = Set<String>()
            var rcloneTargets = Set<[String]>()
            var rcPorts = Set<UInt16>()
            for mount in mounts {
                guard let profile = profiles[mount.id.rawValue], profile.matches(mount) else {
                    throw SettingsError.invalidIdentity
                }
                if let path = mount.expectedSource, mount.backend == .apfsImage,
                   !imagePaths.insert(path).inserted {
                    throw SettingsError.invalidIdentity
                }
                if let rclone = profile.rclone {
                    let remoteName = rclone.remote.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
                    guard rcloneTargets.insert([rclone.cachePath, remoteName]).inserted,
                          [rclone.executable, rclone.configPath, rclone.cachePath].allSatisfy({ path in
                              !mounts.contains { path == $0.mountPoint || path.hasPrefix($0.mountPoint + "/") }
                          }) else { throw SettingsError.invalidIdentity }
                    if let rc = rcloneEndpoints?[mount.id.rawValue] {
                        guard rcPorts.insert(rc.port).inserted, rc.vfs == rclone.remote else {
                            throw SettingsError.invalidIdentity
                        }
                    } else if profile.enabled {
                        throw SettingsError.invalidIdentity
                    }
                }
                if profile.enabled {
                    for dependency in topology.ancestors(of: mount.id) where profiles[dependency.rawValue]?.enabled != true {
                        throw SettingsError.disabledDependency
                    }
                }
            }
        }
        return topology
    }

    public func replacing(mount: MountSpec, profile: StorageProfile,
                          rcloneEndpoint: RcloneEndpoint? = nil) throws -> NativeConfiguration {
        guard let existingProfiles = profiles else {
            if mounts.isEmpty {
                let upgraded = NativeConfiguration(mounts: [], profiles: [:])
                return try upgraded.replacing(mount: mount, profile: profile, rcloneEndpoint: rcloneEndpoint)
            }
            throw SettingsError.migrationRequired
        }
        var profiles = existingProfiles
        var endpoints = rcloneEndpoints ?? [:]
        var volumes = mounts
        if let index = volumes.firstIndex(where: { $0.id == mount.id }) { volumes[index] = mount }
        else { volumes.append(mount) }
        profiles[mount.id.rawValue] = profile
        if mount.backend != .rclone { endpoints.removeValue(forKey: mount.id.rawValue) }
        else if let rcloneEndpoint { endpoints[mount.id.rawValue] = rcloneEndpoint }
        let changed = NativeConfiguration(mounts: volumes, rcloneEndpoints: endpoints, profiles: profiles)
        _ = try changed.requireOperational()
        return changed
    }

    public func removing(id: MountID) throws -> NativeConfiguration {
        let topology = try requireOperational()
        guard topology.mounts[id] != nil else { throw SettingsError.invalidIdentity }
        guard topology.descendants(of: id).isEmpty else { throw SettingsError.dependentMounts }
        var profiles = profiles ?? [:]
        var endpoints = rcloneEndpoints ?? [:]
        profiles.removeValue(forKey: id.rawValue)
        endpoints.removeValue(forKey: id.rawValue)
        return NativeConfiguration(mounts: mounts.filter { $0.id != id },
                                   rcloneEndpoints: endpoints, profiles: profiles)
    }

    public static var directory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/LazyMount Native", isDirectory: true)
    }

    public static func load(directory: URL = NativeConfiguration.directory) throws -> NativeConfiguration {
        try NativeConfigurationStore(directory: directory).load().configuration
    }

    public static func decode(_ data: Data) throws -> NativeConfiguration {
        guard data.count <= 256 * 1024 else { throw SettingsError.invalidSchema }
        let configuration = try JSONDecoder().decode(NativeConfiguration.self, from: data)
        _ = try configuration.topology()
        return configuration
    }

    public func encoded() throws -> Data {
        _ = try topology()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 256 * 1024 else { throw SettingsError.invalidSchema }
        return data
    }

    public func saveNew(directory: URL = NativeConfiguration.directory) throws {
        _ = try NativeConfigurationStore(directory: directory).commit(self,
            expectedRevision: NativeConfigurationStore.emptyRevision)
    }
}

public enum SettingsError: LocalizedError, Equatable {
    case invalidSchema, invalidIdentity, privatePermissions, stateWriterBusy
    case migrationRequired, revisionConflict, dependentMounts, disabledDependency

    public var errorDescription: String? {
        switch self {
        case .invalidSchema: "This configuration version is unsupported or incomplete."
        case .invalidIdentity: "The connection details and mounted volume identity must agree."
        case .privatePermissions: "LazyMount needs its private settings directory and files to be owned by this account."
        case .stateWriterBusy: "Another LazyMount process is updating storage settings."
        case .migrationRequired: "Import the existing settings before managing these volumes."
        case .revisionConflict: "The saved configuration changed. Reload the draft before trying again."
        case .dependentMounts: "Remove the dependent volume configurations before removing this connection."
        case .disabledDependency: "Disable all dependent volumes before disabling this connection."
        }
    }
}

public struct ConfigurationSnapshot: Codable, Sendable {
    public let configuration: NativeConfiguration
    public let revision: String

    public init(configuration: NativeConfiguration, revision: String) {
        self.configuration = configuration
        self.revision = revision
    }
}

/// Shared by the service, local clients and the legacy migration helper. A
/// revision includes the actual persisted bytes so even a concurrent manual
/// change cannot be overwritten by a stale editor.
public struct NativeConfigurationStore: Sendable {
    public struct Prepared: Sendable {
        public let snapshot: ConfigurationSnapshot
        fileprivate let data: Data
    }
    public static let emptyRevision = "absent"
    private let directory: URL

    public init(directory: URL = NativeConfiguration.directory) { self.directory = directory }

    public func prepareStateDirectory() throws {
        let fd = try PrivateFiles.directory(directory, create: true)
        close(fd)
    }

    public func load() throws -> ConfigurationSnapshot {
        let fd: Int32
        do { fd = try PrivateFiles.directory(directory, create: false) }
        catch let error as POSIXError where error.code == .ENOENT { return Self.empty }
        defer { close(fd) }
        return try Self.load(from: fd)
    }

    public func commit(_ configuration: NativeConfiguration, expectedRevision: String) throws -> ConfigurationSnapshot {
        try commit(prepare(configuration), expectedRevision: expectedRevision)
    }

    public func prepare(_ configuration: NativeConfiguration) throws -> Prepared {
        let data = try configuration.encoded()
        return Prepared(snapshot: ConfigurationSnapshot(configuration: configuration, revision: Self.revision(data)),
                        data: data)
    }

    public func commit(_ prepared: Prepared, expectedRevision: String) throws -> ConfigurationSnapshot {
        let fd = try PrivateFiles.directory(directory, create: true)
        defer { close(fd) }
        let lock = openat(fd, "config.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw LocalPath.error() }
        defer { close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o077 == 0 else {
            throw SettingsError.privatePermissions
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw SettingsError.stateWriterBusy }
        let current = try Self.load(from: fd)
        guard current.revision == expectedRevision else { throw SettingsError.revisionConflict }
        if current.configuration.schemaVersion == 2, prepared.snapshot.configuration.schemaVersion != 2 {
            throw SettingsError.invalidSchema
        }
        try PrivateFiles.write(prepared.data, name: "config.json", in: fd, replace: expectedRevision != Self.emptyRevision)
        return prepared.snapshot
    }

    private static let empty = ConfigurationSnapshot(configuration: NativeConfiguration(mounts: []),
                                                      revision: emptyRevision)

    private static func load(from fd: Int32) throws -> ConfigurationSnapshot {
        guard let data = try PrivateFiles.read("config.json", from: fd) else { return empty }
        return ConfigurationSnapshot(configuration: try NativeConfiguration.decode(data), revision: revision(data))
    }

    private static func revision(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum PrivateFiles {
    static func directory(_ url: URL, create: Bool) throws -> Int32 {
        if create {
            let parent = try LocalPath.openDirectory(url.deletingLastPathComponent().path)
            defer { close(parent) }
            if mkdirat(parent, url.lastPathComponent, 0o700) != 0, errno != EEXIST { throw LocalPath.error() }
        }
        let fd = try LocalPath.openDirectory(url.path)
        guard LocalPath.ownedDirectory(fd, privateOnly: true) else {
            close(fd)
            throw SettingsError.privatePermissions
        }
        return fd
    }

    static func read(_ name: String, from directory: Int32) throws -> Data? {
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalPath.error() }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & 0o077 == 0,
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size <= 256 * 1024
        else { throw SettingsError.privatePermissions }
        let handle = FileHandle(fileDescriptor: fd)
        var data = Data()
        while let chunk = try handle.read(upToCount: 8192), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 256 * 1024 else { throw SettingsError.invalidSchema }
        }
        return data
    }

    static func write(_ content: Data, name: String, in directory: Int32, replace: Bool) throws {
        let temp = UUID().uuidString + ".tmp"
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LocalPath.error() }
        defer { close(fd); unlinkat(directory, temp, 0) }
        try FileHandle(fileDescriptor: fd).write(contentsOf: content)
        guard fsync(fd) == 0 else { throw LocalPath.error() }
        let flags: UInt32 = replace ? 0 : UInt32(RENAME_EXCL)
        guard renameatx_np(directory, temp, directory, name, flags) == 0 else { throw LocalPath.error() }
    }
}

public actor NativeStateStore {
    private let directory: Int32
    private let lock: Int32

    public init(url: URL = NativeConfiguration.directory) throws {
        let directory = try PrivateFiles.directory(url, create: true)
        let lock = openat(directory, "shadow.lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if lock >= 0 { close(lock) }
            close(directory)
            throw SettingsError.stateWriterBusy
        }
        self.directory = directory
        self.lock = lock
    }

    deinit { close(lock); close(directory) }

    public func recover() throws -> EngineReport? {
        guard let data = try PrivateFiles.read("shadow.json", from: directory) else { return nil }
        let report: EngineReport
        struct Header: Decodable { let schemaVersion: Int }
        let decoder = JSONDecoder()
        if let header = try? decoder.decode(Header.self, from: data), header.schemaVersion != 1 {
            throw SettingsError.invalidSchema
        }
        do { report = try decoder.decode(EngineReport.self, from: data) }
        catch {
            let name = "shadow-corrupt-" + UUID().uuidString + ".json"
            guard renameatx_np(directory, "shadow.json", directory, name, UInt32(RENAME_EXCL)) == 0
            else { throw LocalPath.error() }
            return nil
        }
        guard report.schemaVersion == 1 else { throw SettingsError.invalidSchema }
        return report
    }

    public func save(_ report: EngineReport) throws {
        let data = try JSONEncoder().encode(report)
        try PrivateFiles.write(data, name: "shadow.json", in: directory, replace: true)
    }
}
