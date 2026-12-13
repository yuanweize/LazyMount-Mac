import Foundation
import LazyMountCore
import XCTest
@testable import LazyMountMac

final class ConfigurationTests: XCTestCase {
    let nas = MountID("nas")
    let image = MountID("image")
    let volumeID = UUID()

    var share: MountSpec {
        MountSpec(id: nas, backend: .smb, mountPoint: "/Volumes/Files",
                  expectedSource: "//example.org:1445/Files")
    }

    var shareWithAccount: MountSpec {
        MountSpec(id: nas, backend: .smb, mountPoint: "/Volumes/Files",
                  expectedSource: "//Operator@example.org:1445/Files")
    }

    var smbProfile: StorageProfile {
        StorageProfile(displayName: "Files", engine: .netFS, provider: .smb,
                       smb: SMBProfile(host: "example.org", port: 1445, share: "Files", account: "operator"))
    }

    var imageMount: MountSpec {
        MountSpec(id: image, backend: .apfsImage, mountPoint: "/Volumes/Backup",
                  expectedSource: "/Volumes/Files/backup.sparsebundle", expectedUUID: volumeID,
                  dependencies: [nas])
    }

    var imageProfile: StorageProfile {
        StorageProfile(displayName: "Backup", engine: .diskImages2, provider: .local,
                       composition: .apfsSparsebundle)
    }

    func testV1DecodesButRequiresExplicitMigrationForOperations() throws {
        let versionOne = NativeConfiguration(mounts: [share])
        let decoded = try NativeConfiguration.decode(versionOne.encoded())
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.mounts, [share])
        XCTAssertThrowsError(try decoded.requireOperational()) {
            XCTAssertEqual($0 as? SettingsError, .migrationRequired)
        }
    }

    func testDraftCanRenameAndRemoveLeafWithoutLosingTopology() throws {
        let empty = NativeConfiguration(mounts: [])
        let one = try empty.replacing(mount: shareWithAccount, profile: smbProfile)
        let two = try one.replacing(mount: imageMount, profile: imageProfile)
        XCTAssertEqual(try two.requireOperational().ancestors(of: image), [nas])
        XCTAssertEqual(two.profile(for: image), imageProfile)
        XCTAssertThrowsError(try two.removing(id: nas)) {
            XCTAssertEqual($0 as? SettingsError, .dependentMounts)
        }
        XCTAssertThrowsError(try two.replacing(mount: shareWithAccount, profile: smbProfile.withEnabled(false))) {
            XCTAssertEqual($0 as? SettingsError, .disabledDependency)
        }
        let leavesRemoved = try two.removing(id: image)
        let disabled = try leavesRemoved.replacing(mount: shareWithAccount, profile: smbProfile.withEnabled(false))
        XCTAssertEqual(disabled.mounts.count, 1)
        XCTAssertEqual(disabled.profile(for: nas)?.enabled, false)
    }

    func testSchemaRejectsInconsistentEndpointAndUnsafeArguments() throws {
        let blank = NativeConfiguration(mounts: [], profiles: [:])
        XCTAssertThrowsError(try blank.replacing(mount: share, profile: smbProfile))
        XCTAssertTrue(RcloneArguments.valid(["--vfs-cache-mode", "full", "--async-read=false",
                                             "--exclude", "has spaces", "--volname", "Archive"]))
        XCTAssertFalse(RcloneArguments.valid(["--config=/tmp/injected"]))
        XCTAssertFalse(RcloneArguments.valid(["--cache-dir", "/tmp/injected"]))
        XCTAssertFalse(RcloneArguments.valid(["--rc-addr", "0.0.0.0:5572"]))
        XCTAssertFalse(RcloneArguments.valid(["--dir-cache-time", "--no-checksum"]))
        XCTAssertFalse(RcloneArguments.valid(["--vfs-cache-mode", "unrecognized"]))
    }

    func testStoreRejectsStaleRevisionAndPreservesCurrentFile() throws {
        let root = URL(fileURLWithPath: "/private/tmp/lazymount-config-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeConfigurationStore(directory: root)
        let empty = try store.load()
        let candidate = try empty.configuration.replacing(mount: shareWithAccount, profile: smbProfile)
        let committed = try store.commit(candidate, expectedRevision: empty.revision)
        XCTAssertEqual(try store.load().revision, committed.revision)
        let removed = try candidate.removing(id: nas)
        XCTAssertThrowsError(try store.commit(removed, expectedRevision: empty.revision)) {
            XCTAssertEqual($0 as? SettingsError, .revisionConflict)
        }
        XCTAssertEqual(try store.load().configuration.mounts, [shareWithAccount])
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("config.json").path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try store.commit(NativeConfiguration(mounts: []), expectedRevision: committed.revision))
        XCTAssertTrue(try store.commit(removed, expectedRevision: committed.revision).configuration.mounts.isEmpty)
    }

    func testSchemaRejectsRcloneAsSparsebundleBacking() throws {
        let cloud = MountID("cloud")
        let remote = MountSpec(id: cloud, backend: .rclone, mountPoint: "/Volumes/Cloud",
                               expectedSource: "example:/")
        let endpoint = RcloneEndpoint(port: 44555, vfs: "example:", keychainAccount: "test")
        let profile = StorageProfile(displayName: "Cloud", engine: .rcloneNFS, provider: .rclone,
            rclone: RcloneProfile(executable: "/usr/local/bin/rclone", remote: "example:",
                configPath: "/private/tmp/config", cachePath: "/private/tmp/cache"))
        let config = try NativeConfiguration(mounts: [], profiles: [:])
            .replacing(mount: remote, profile: profile, rcloneEndpoint: endpoint)
        let unsupported = MountSpec(id: image, backend: .apfsImage, mountPoint: "/Volumes/Backup",
            expectedSource: "/Volumes/Cloud/image.sparsebundle", expectedUUID: volumeID,
            dependencies: [cloud])
        XCTAssertThrowsError(try config.replacing(mount: unsupported, profile: imageProfile))
        XCTAssertEqual(StorageEngine.rcloneNFS.capabilities[.apfsBacking], .unsupported)
    }

    func testOneWriterForSameRcloneRemoteAndCacheAcrossConfigurationAliases() throws {
        let first = MountSpec(id: MountID("cloud-a"), backend: .rclone,
                              mountPoint: "/Volumes/CloudA", expectedSource: "example:a")
        let second = MountSpec(id: MountID("cloud-b"), backend: .rclone,
                               mountPoint: "/Volumes/CloudB", expectedSource: "example:b")
        func profile(_ remote: String, _ path: String) -> StorageProfile {
            StorageProfile(displayName: "Cloud", engine: .rcloneNFS, provider: .rclone,
                rclone: RcloneProfile(executable: "/usr/local/bin/rclone", remote: remote,
                    configPath: path, cachePath: "/private/tmp/cache"))
        }
        let one = try NativeConfiguration(mounts: [], profiles: [:])
            .replacing(mount: first, profile: profile("example:a", "/private/tmp/first-config"),
                       rcloneEndpoint: RcloneEndpoint(port: 44555, vfs: "example:a", keychainAccount: "first"))
        XCTAssertThrowsError(try one.replacing(mount: second,
            profile: profile("example:b", "/private/tmp/second-config"),
            rcloneEndpoint: RcloneEndpoint(port: 44556, vfs: "example:b", keychainAccount: "second")))
    }
}
