import CryptoKit
import Darwin
import Foundation
import LazyMountCore

public enum LegacyMigrationIssue: String, Codable, Hashable, Sendable {
    case incompleteInstallation, unrecognizedLaunchAgent, unsupportedSettings, credentialReview
    case configurationConflict, smbIdentityNeedsReview, imageIdentityNeedsReview
    case rcloneIdentityNeedsReview, rcloneExecutableMissing, rcloneConfigurationMissing
    case nativeIdentityNeedsReview
}

public struct LegacyInstallation: Codable, Equatable, Sendable {
    public let generation: Int?
    public let launchAgentLabels: [String]
    /// Only known files with verified ownership, regular type, and secure
    /// permissions. These hashes are for review, not permission to remove.
    public let files: [FileRecord]

    public struct FileRecord: Codable, Equatable, Sendable {
        public let relativePath: String
        public let sha256: String
        public let mode: UInt16
        public let owner: UInt32
    }
}

public struct LegacyMigrationPlan: Sendable {
    public let configuration: NativeConfiguration
    public let added: [MountID]
    public let issues: [LegacyMigrationIssue]
    public let installations: [LegacyInstallation]
    public let hasLegacyConfiguration: Bool
    public let pending: [LegacyStorageReview]
    public var canImport: Bool { configuration.schemaVersion == 2 && !added.isEmpty }
}

/// The offline draft retains unresolved paths for the guided editor without
/// inventing a filesystem UUID, kernel mount source, or credential.
public struct LegacyStorageReview: Sendable {
    public let backend: Backend
    public let name: String
    public let mountPoint: String
    public let imagePath: String?
    public let rclone: RcloneProfile?
}

public enum LegacyMigration {
    public static func discover(
        home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        current: NativeConfiguration
    ) throws -> LegacyMigrationPlan {
        _ = try current.topology()
        var issues = Set<LegacyMigrationIssue>()
        let files = try installedFiles(home: home, issues: &issues)
        let script = files["Scripts/mount_manager.sh"]?.text
        let local = files["Scripts/mount_manager.local.sh"]?.text
        if files["Scripts/mount_manager.sh"] != nil && script == nil ||
            files["Scripts/mount_manager.local.sh"] != nil && local == nil { issues.insert(.unsupportedSettings) }
        let labels = launchAgents(files, home: home, issues: &issues)
        if (script == nil && (local != nil || !labels.isEmpty)) || (script != nil && labels.isEmpty) {
            issues.insert(.incompleteInstallation)
        }
        var legacy = LegacySettings()
        if let script { legacy.read(script, standalone: false, issues: &issues) }
        if let local { legacy.read(local, standalone: true, issues: &issues) }
        let generation = legacy.generation ?? (files["Scripts/lazymount_runtime.py"] != nil ? 3 : nil)
        let installations = files.isEmpty ? [] : [
            LegacyInstallation(generation: generation, launchAgentLabels: labels,
                               files: files.values.map(\.record).sorted { $0.relativePath < $1.relativePath })
        ]
        let values = legacy.resolve(home: home.path, issues: &issues)
        var importer = Importer(current: current, issues: issues)
        // Preserve the saved SMB and APFS identities when upgrading the early
        // Swift observer, even if the NAS and old shell installation are gone.
        importer.importNativeObserverIdentities()
        importer.importSMB(values)
        importer.importImage(values)
        importer.importRclone(values, arguments: legacy.mountArguments, home: home)
        return importer.plan(installations: installations, hasLegacyConfiguration: script != nil || local != nil)
    }

    private struct InputFile {
        let data: Data
        let record: LegacyInstallation.FileRecord
        var text: String? { String(data: data, encoding: .utf8) }
    }

    private static let supportedLabels: Set<String> = ["com.example.mountmanager", "com.lazymount"]

    private static func installedFiles(home: URL, issues: inout Set<LegacyMigrationIssue>) throws -> [String: InputFile] {
        let candidates = [
            "Scripts/mount_manager.sh", "Scripts/mount_manager.local.sh", "Scripts/lazymount_runtime.py",
            "Library/LaunchAgents/com.example.mountmanager.plist", "Library/LaunchAgents/com.lazymount.plist"
        ]
        var files: [String: InputFile] = [:]
        for path in candidates {
            do { files[path] = try read(home: home, relativePath: path) }
            catch let error as POSIXError where error.code == .ENOENT { continue }
            catch { issues.insert(.unsupportedSettings) }
        }
        return files
    }

    private static func read(home: URL, relativePath: String) throws -> InputFile {
        let url = home.appendingPathComponent(relativePath)
        let folder = try LocalPath.openDirectory(url.deletingLastPathComponent().path)
        defer { close(folder) }
        let descriptor = openat(folder, url.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw LocalPath.error() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_nlink == 1, info.st_size <= 256 * 1024 else { throw SettingsError.privatePermissions }
        let data = try handle.read(upToCount: 256 * 1024 + 1) ?? Data()
        var after = stat()
        guard data.count == info.st_size, fstat(descriptor, &after) == 0,
              after.st_size == info.st_size, after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw SettingsError.revisionConflict }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return InputFile(data: data, record: .init(relativePath: relativePath, sha256: hash,
                                                    mode: UInt16(info.st_mode & 0o777), owner: info.st_uid))
    }

    private static func launchAgents(
        _ files: [String: InputFile], home: URL, issues: inout Set<LegacyMigrationIssue>
    ) -> [String] {
        let script = home.appendingPathComponent("Scripts/mount_manager.sh").path
        let labels = files.values.filter { $0.record.relativePath.hasSuffix(".plist") }.compactMap { file -> String? in
            guard let plist = (try? PropertyListSerialization.propertyList(from: file.data, format: nil)) as? [String: Any],
                  let label = plist["Label"] as? String, supportedLabels.contains(label),
                  plist["Program"] == nil || plist["Program"] as? String == "/bin/bash",
                  plist["ProgramArguments"] as? [String] == ["/bin/bash", script]
            else { issues.insert(.unrecognizedLaunchAgent); return nil }
            return label
        }
        return Set(labels).sorted()
    }

    private struct Importer {
        let current: NativeConfiguration
        var candidate: NativeConfiguration
        var issues: Set<LegacyMigrationIssue>
        var added: [MountID] = []
        var pending: [LegacyStorageReview] = []
        var legacySMBMount: String?
        var conflictedBackingPaths: Set<String> = []
        var unresolvedNative: Bool { current.schemaVersion == 1 &&
            current.mounts.contains { mount in !candidate.mounts.contains(where: { $0.id == mount.id }) }
        }

        init(current: NativeConfiguration, issues: Set<LegacyMigrationIssue>) {
            self.current = current
            candidate = current.schemaVersion == 2 ? current : NativeConfiguration(mounts: [], profiles: [:])
            self.issues = issues
        }

        func plan(installations: [LegacyInstallation], hasLegacyConfiguration: Bool) -> LegacyMigrationPlan {
            var diagnostics = issues
            if unresolvedNative { diagnostics.insert(.nativeIdentityNeedsReview) }
            return LegacyMigrationPlan(configuration: unresolvedNative ? current : candidate,
                                       added: unresolvedNative ? [] : added,
                                       issues: diagnostics.sorted { $0.rawValue < $1.rawValue },
                                       installations: installations, hasLegacyConfiguration: hasLegacyConfiguration,
                                       pending: pending)
        }

        mutating func importNativeObserverIdentities() {
            guard current.schemaVersion == 1, let topology = try? current.topology() else { return }
            for id in topology.mountOrder {
                guard let mount = topology.mounts[id], let source = mount.expectedSource,
                      mount.dependencies.allSatisfy({ candidate.profile(for: $0) != nil }) else { continue }
                let name = (mount.mountPoint as NSString).lastPathComponent
                switch mount.backend {
                case .smb:
                    guard let smb = Self.smbSource(source) else { continue }
                    insert(mount, profile: .init(displayName: name, enabled: false, autoMount: false,
                                                 engine: .netFS, provider: .smb, smb: smb))
                case .apfsImage:
                    insert(mount, profile: Self.imageProfile(name: name, path: source, values: [:]))
                case .rclone:
                    // Its shadow identity does not include an executable or
                    // config path. Import from matching shell settings below.
                    continue
                }
            }
        }

        mutating func importSMB(_ values: [String: String]) {
            guard enabled("SMB_ENABLED", values: values), values.keys.contains(where: { $0.hasPrefix("SMB_") }) else { return }
            let host = values["SMB_HOST"] ?? values["SMB_IP"]
            let share = values["SMB_SHARE"]
            let account = values["SMB_USER"]
            var sourceURL = values["SMB_URL"].flatMap(URLComponents.init(string:))
            if sourceURL?.password != nil {
                sourceURL?.password = nil
                issues.insert(.credentialReview)
            }
            let configured = values["SMB_EXPECTED_SOURCE"].flatMap(Self.smbSource)
            let url = sourceURL.flatMap { $0.scheme == "smb" ? $0.string : nil }
                .flatMap { Self.smbSource(String($0.dropFirst(4))) }
            if account == "your_username" && share == "SharedFolder" &&
                (url == nil || url?.account == "your_username" && url?.share == "SharedFolder") { return }
            let port = values["SMB_PORT"].flatMap(UInt16.init)
            let mixed: SMBProfile? = if let host = url?.host ?? host, let share = url?.share ?? share,
                                         let account = url?.account ?? account,
                                         values["SMB_PORT"] == nil || port != nil {
                SMBProfile(host: host, port: port ?? url?.port ?? configured?.port ?? 445,
                           share: share, account: account)
            } else { nil }
            guard let smb = mixed ?? configured, let target = smb.url,
                  var components = URLComponents(url: target, resolvingAgainstBaseURL: false) else {
                issues.insert(.smbIdentityNeedsReview)
                return
            }
            components.user = smb.account
            guard let encoded = components.string, encoded.hasPrefix("smb:"),
                  !smb.share.contains("/"), smb.port > 0 else {
                issues.insert(.smbIdentityNeedsReview)
                return
            }
            let inferred = String(encoded.dropFirst(4))
            let point = values["SMB_MOUNT_POINT"] ?? "/Volumes/" + smb.share
            let matching = current.mounts.first { $0.backend == .smb && $0.mountPoint == point }
            let id = matching?.id ?? MountID("smb")
            let source = values["SMB_EXPECTED_SOURCE"].flatMap { $0.isEmpty ? nil : $0 } ?? inferred
            guard smb.matches(source), matching?.expectedSource.map({ SMBIdentity.equivalent($0, source) }) != false,
                  LocalPath.canonical(point) else {
                issues.insert(.configurationConflict)
                conflictedBackingPaths.insert(point)
                return
            }
            let spec = matching ?? MountSpec(id: id, backend: .smb, mountPoint: point, expectedSource: source)
            let profile = StorageProfile(displayName: smb.share, enabled: false, autoMount: false,
                                         engine: .netFS, provider: .smb, smb: smb)
            insert(spec, profile: profile, compareProfile: current.schemaVersion == 2)
            if candidate.mounts.contains(where: { $0.id == id && $0.mountPoint == point && $0.backend == .smb &&
                $0.expectedSource.map { SMBIdentity.equivalent($0, source) } == true }) {
                legacySMBMount = point
            } else {
                conflictedBackingPaths.insert(point)
            }
        }

        mutating func importImage(_ values: [String: String]) {
            guard let path = values["BUNDLE_PATH"], !path.isEmpty else { return }
            let name = values["BUNDLE_VOLUME_NAME"].flatMap { $0.isEmpty ? nil : $0 } ??
                URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let point = "/Volumes/" + name
            let currentImage = current.mounts.first { $0.backend == .apfsImage && $0.expectedSource == path }
            let explicitPin = values["BUNDLE_VOLUME_UUID"].flatMap(UUID.init(uuidString:))
            if let explicitPin, let currentPin = currentImage?.expectedUUID, explicitPin != currentPin {
                issues.insert(.configurationConflict)
                return
            }
            guard let pin = currentImage?.expectedUUID ?? explicitPin,
                  !conflictedBackingPaths.contains(where: { path.hasPrefix($0 + "/") }) else {
                issues.insert(.imageIdentityNeedsReview)
                pending.append(LegacyStorageReview(backend: .apfsImage, name: name, mountPoint: point,
                                                   imagePath: path, rclone: nil))
                return
            }
            let backing = candidate.mounts.filter { path.hasPrefix($0.mountPoint + "/") }
                .max { $0.mountPoint.count < $1.mountPoint.count }
            if let backing, backing.backend != .smb { issues.insert(.imageIdentityNeedsReview); return }
            let assumedSMB = legacySMBMount ?? values["SMB_MOUNT_POINT"] ??
                values["SMB_SHARE"].map { "/Volumes/" + $0 }
            if backing == nil, let assumedSMB, path.hasPrefix(assumedSMB + "/") {
                issues.insert(.imageIdentityNeedsReview)
                pending.append(LegacyStorageReview(backend: .apfsImage, name: name, mountPoint: point,
                                                   imagePath: path, rclone: nil))
                return
            }
            let spec = currentImage ?? MountSpec(id: MountID("apfs"), backend: .apfsImage, mountPoint: point,
                                                 expectedSource: path, expectedUUID: pin,
                                                 dependencies: backing.map { [$0.id] } ?? [])
            insert(spec, profile: Self.imageProfile(name: name, path: path, values: values))
        }

        mutating func importRclone(_ values: [String: String], arguments: [String], home: URL) {
            guard enabled("RCLONE_ENABLED", values: values),
                  let remote = values["RCLONE_REMOTE"], !remote.hasPrefix("your-remote:"),
                  let point = values["RCLONE_MOUNT_POINT"] else { return }
            let related = current.mounts.first { $0.mountPoint == point && $0.backend == .rclone }
            let name = (point as NSString).lastPathComponent
            let parsed = Self.rcloneArguments(arguments)
            guard let parsed else { issues.insert(.unsupportedSettings); return }
            let executable = values["RCLONE_BIN"] ?? "/usr/local/bin/rclone"
            let config = parsed.config ?? values["RCLONE_CONFIG"] ?? home.appendingPathComponent(".config/rclone/rclone.conf").path
            let cache = parsed.cache ?? values["RCLONE_CACHE_DIR"] ?? home.appendingPathComponent("Library/Caches/rclone").path
            let profile = RcloneProfile(executable: executable, remote: remote, configPath: config, cachePath: cache,
                                        arguments: parsed.mount, reachabilityHint: values["RCLONE_IP"])
            guard profile.isValid, LocalPath.canonical(point) else { issues.insert(.unsupportedSettings); return }
            if current.schemaVersion == 2, let related, let stored = current.profile(for: related.id)?.rclone {
                if remote != stored.remote || values["RCLONE_CONFIG"] != nil && config != stored.configPath ||
                    values["RCLONE_CACHE_DIR"] != nil && cache != stored.cachePath {
                    issues.insert(.configurationConflict)
                }
                return
            }
            // Only inspect the standard local install layouts. A custom
            // path may live on an unavailable filesystem and is checked
            // during the user's explicit validation step.
            if ["/usr/local/bin/", "/opt/homebrew/bin/", "/opt/local/bin/", home.path + "/.local/bin/"]
                .contains(where: { executable.hasPrefix($0) }), RcloneDependencies.canonicalExecutable(executable) == nil {
                issues.insert(.rcloneExecutableMissing)
            }
            if config == home.appendingPathComponent(".config/rclone/rclone.conf").path,
               !FileManager.default.fileExists(atPath: config) { issues.insert(.rcloneConfigurationMissing) }
            guard let source = related?.expectedSource ?? values["RCLONE_EXPECTED_SOURCE"], !source.isEmpty,
                  !source.contains("://"), !source.contains("@") else {
                issues.insert(.rcloneIdentityNeedsReview)
                pending.append(LegacyStorageReview(backend: .rclone, name: name, mountPoint: point,
                                                   imagePath: nil, rclone: profile))
                return
            }
            let spec = related ?? MountSpec(id: MountID("rclone"), backend: .rclone, mountPoint: point, expectedSource: source)
            let endpoint = related.flatMap { current.rcloneEndpoints?[$0.id.rawValue] }
            insert(spec, profile: .init(displayName: name, enabled: false, autoMount: false,
                                        engine: .rcloneFUSE, provider: .rclone, rclone: profile),
                   endpoint: endpoint?.vfs == remote ? endpoint : nil)
        }

        private mutating func enabled(_ key: String, values: [String: String]) -> Bool {
            switch values[key] {
            case nil, "true": return true
            case "false": return false
            default:
                issues.insert(.unsupportedSettings)
                return false
            }
        }

        mutating func insert(_ spec: MountSpec, profile: StorageProfile, endpoint: RcloneEndpoint? = nil,
                             compareProfile: Bool = false) {
            if let existing = candidate.mounts.first(where: { $0.id == spec.id || $0.mountPoint == spec.mountPoint }) {
                if existing != spec || compareProfile && candidate.profile(for: existing.id)?.smb.map({ saved in
                    guard let incoming = profile.smb else { return true }
                    return saved.host.caseInsensitiveCompare(incoming.host) != .orderedSame ||
                        saved.port != incoming.port || saved.account.caseInsensitiveCompare(incoming.account) != .orderedSame ||
                        saved.share != incoming.share
                }) == true {
                    issues.insert(.configurationConflict)
                }
                return
            }
            do {
                candidate = try candidate.replacing(mount: spec, profile: profile, rcloneEndpoint: endpoint)
                added.append(spec.id)
            } catch { issues.insert(.configurationConflict) }
        }

        private static func smbSource(_ source: String) -> SMBProfile? {
            guard let url = URLComponents(string: "smb:" + source), let host = url.host, let account = url.user,
                  url.path.hasPrefix("/"), url.path.split(separator: "/").count == 1,
                  url.password == nil, url.query == nil, url.fragment == nil,
                  let port = UInt16(exactly: url.port ?? 445), port > 0 else { return nil }
            return SMBProfile(host: host, port: port, share: String(url.path.dropFirst()), account: account)
        }

        private static func imageProfile(name: String, path: String, values: [String: String]) -> StorageProfile {
            StorageProfile(displayName: name, enabled: false, autoMount: false,
                           checkIntervalSeconds: values["BUNDLE_CHECK_INTERVAL"].flatMap(Int.init) ?? 300,
                           recoveryIntervalSeconds: values["BUNDLE_RECOVERY_COOLDOWN"].flatMap(Int.init) ?? 3600,
                           engine: .diskImages2, provider: .local,
                           composition: path.hasSuffix(".sparsebundle") ? .apfsSparsebundle : .localDiskImage)
        }

        private static func rcloneArguments(_ input: [String]) -> (mount: [String], config: String?, cache: String?)? {
            var tokens = input.makeIterator()
            var mount: [String] = []
            var config: String?
            var cache: String?
            while let argument = tokens.next() {
                let split = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                switch split.first {
                case "--config":
                    guard config == nil, let value = split.count > 1 ? String(split[1]) : tokens.next(),
                          LocalPath.canonical(value) else { return nil }
                    config = value
                case "--cache-dir":
                    guard cache == nil, let value = split.count > 1 ? String(split[1]) : tokens.next(),
                          LocalPath.canonical(value) else { return nil }
                    cache = value
                default: mount.append(argument)
                }
            }
            guard RcloneArguments.valid(mount) else { return nil }
            return (mount, config, cache)
        }
    }
}
