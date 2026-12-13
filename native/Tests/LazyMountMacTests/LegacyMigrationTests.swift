import Foundation
import LazyMountCore
import XCTest
@testable import LazyMountMac

final class LegacyMigrationTests: XCTestCase {
    private let empty = NativeConfiguration(mounts: [], profiles: [:])
    private let pin = UUID(uuidString: "7F6D4341-C91A-4F62-9D8F-E6A14B3D4891")!
    private var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("HistoricalMigrationFixtures", isDirectory: true)
    }

    func testV1EmbeddedSettingsAndRenamedLaunchAgentImportOffline() throws {
        try withHome { home in
            let script = try fixture("v1.conf")
                .replacingOccurrences(of: "192.168.1.100", with: "offline.example.test")
                .replacingOccurrences(of: "your_username", with: "reader")
                .replacingOccurrences(of: "SharedFolder", with: "Personal Files")
            try write(script, "Scripts/mount_manager.sh", in: home)
            let plist = try fixture("v1.plist").replacingOccurrences(of: "/Users/YOUR_USERNAME", with: home.path)
            try write(plist, "Library/LaunchAgents/com.lazymount.plist", in: home)

            let plan = try LegacyMigration.discover(home: home, current: empty)
            XCTAssertTrue(plan.canImport)
            XCTAssertEqual(plan.installations.first?.generation, 1)
            XCTAssertEqual(plan.installations.first?.launchAgentLabels, ["com.example.mountmanager"])
            XCTAssertEqual(plan.added, [MountID("smb")])
            XCTAssertEqual(plan.configuration.mounts.first?.mountPoint, "/Volumes/Personal Files")
            XCTAssertEqual(plan.configuration.profile(for: MountID("smb"))?.smb?.host, "offline.example.test")
            XCTAssertEqual(plan.configuration.profile(for: MountID("smb"))?.enabled, false)
            XCTAssertTrue(plan.issues.isEmpty)
        }
    }

    func testV2LocalOverridesKeepCloudDraftAndImageWithoutInventingIdentity() throws {
        try withHome { home in
            try write(fixture("v2.conf"), "Scripts/mount_manager.sh", in: home)
            let overrides = try fixture("v2.local.conf")
                .replacingOccurrences(of: "your-remote:/path/to/folder", with: "archive:Documents")
                .replacingOccurrences(of: "your_username", with: "reader")
                .replacingOccurrences(of: "SharedFolder", with: "Files")
                .replacingOccurrences(of: "192.168.1.100", with: "offline.example.test")
            try write(overrides + "\nRCLONE_BIN=\"$HOME/.local/bin/rclone\"\n", "Scripts/mount_manager.local.sh", in: home)
            let plan = try LegacyMigration.discover(home: home, current: empty)
            XCTAssertEqual(plan.installations.first?.generation, 2)
            XCTAssertEqual(plan.added, [MountID("smb")])
            XCTAssertTrue(plan.issues.contains(.imageIdentityNeedsReview))
            XCTAssertTrue(plan.issues.contains(.rcloneExecutableMissing))
            XCTAssertTrue(plan.issues.contains(.rcloneIdentityNeedsReview))
            XCTAssertEqual(plan.pending.first { $0.backend == .apfsImage }?.imagePath,
                           "/Volumes/Files/my_secure_disk.sparsebundle")
            let cloud = try XCTUnwrap(plan.pending.first { $0.backend == .rclone }?.rclone)
            XCTAssertEqual(cloud.remote, "archive:Documents")
            XCTAssertEqual(cloud.executable, home.appendingPathComponent(".local/bin/rclone").path)
            XCTAssertTrue(cloud.arguments.contains("--async-read=true"))
        }
    }

    func testV3PartialInstallationImportsPinnedSMBBackedImageAndSharedRemote() throws {
        try withHome { home in
            try write(fixture("v3.conf"), "Scripts/mount_manager.sh", in: home)
            try write("""
            SMB_IP=offline.example.test
            SMB_USER=reader
            SMB_SHARE=Files
            BUNDLE_PATH="${SMB_MOUNT_POINT}/image.sparsebundle"
            BUNDLE_VOLUME_NAME=Backup
            BUNDLE_VOLUME_UUID=\(pin.uuidString)
            BUNDLE_CHECK_INTERVAL=900
            BUNDLE_RECOVERY_COOLDOWN=7200
            RCLONE_REMOTE=archive:Files
            RCLONE_EXPECTED_SOURCE=archive:Files
            RCLONE_CONFIG="$HOME/.config/rclone/rclone.conf"
            RCLONE_CACHE_DIR="$HOME/Library/Caches/rclone"
            """, "Scripts/mount_manager.local.sh", in: home)
            let first = try LegacyMigration.discover(home: home, current: empty)
            XCTAssertTrue(first.issues.contains(.incompleteInstallation))
            XCTAssertEqual(first.installations.first?.generation, 3)
            XCTAssertEqual(Set(first.added), [MountID("smb"), MountID("apfs"), MountID("rclone")])
            let image = try XCTUnwrap(first.configuration.mounts.first { $0.backend == .apfsImage })
            XCTAssertEqual(image.expectedUUID, pin)
            XCTAssertEqual(image.dependencies, [MountID("smb")])
            XCTAssertEqual(first.configuration.profile(for: image.id)?.recoveryIntervalSeconds, 7200)
            XCTAssertEqual(first.configuration.profile(for: image.id)?.checkIntervalSeconds, 900)
            XCTAssertEqual(first.configuration.profile(for: MountID("rclone"))?.enabled, false)
            XCTAssertNoThrow(try first.configuration.requireOperational())
            let rerun = try LegacyMigration.discover(home: home, current: first.configuration)
            XCTAssertEqual(rerun.added, [])
            XCTAssertEqual(try first.configuration.encoded(), try rerun.configuration.encoded())
        }
    }

    func testV4ObserverMigrationPreservesIDsAndBlocksDroppingAnUnresolvedVolume() throws {
        try withHome { home in
            let observer = try NativeConfiguration.decode(Data(fixture("v4-shadow.json").utf8))
            let plan = try LegacyMigration.discover(home: home, current: observer)
            XCTAssertTrue(plan.canImport)
            XCTAssertEqual(plan.configuration.mounts, observer.mounts)
            XCTAssertEqual(plan.configuration.profile(for: MountID("historic-nas"))?.enabled, false)
            XCTAssertEqual(plan.configuration.profile(for: MountID("historic-apfs"))?.engine, .diskImages2)

            let remote = MountSpec(id: MountID("known-cloud"), backend: .rclone, mountPoint: "/Volumes/Cloud",
                                   expectedSource: "example:Documents")
            let unresolved = NativeConfiguration(mounts: observer.mounts + [remote])
            let blocked = try LegacyMigration.discover(home: home, current: unresolved)
            XCTAssertFalse(blocked.canImport)
            XCTAssertTrue(blocked.issues.contains(.nativeIdentityNeedsReview))
            XCTAssertEqual(blocked.configuration.mounts, unresolved.mounts)
        }
    }

    func testUnsafeLegacyInputAndConflictingNativeConfigurationArePreserved() throws {
        try withHome { home in
            try write("""
            SMB_IP=offline.example.test
            SMB_USER=reader
            SMB_SHARE=Files
            SMB_PASSWORD='synthetic-password'
            BUNDLE_PATH="${SMB_MOUNT_POINT}/image.sparsebundle"
            BUNDLE_VOLUME_NAME=Backup
            BUNDLE_VOLUME_UUID=\(pin.uuidString)
            RCLONE_REMOTE="$(touch /unexpected)"
            RCLONE_MOUNT_POINT="$HOME/Mounts/Archive"
            """, "Scripts/mount_manager.local.sh", in: home)
            let id = MountID("smb")
            let existing = try empty.replacing(
                mount: MountSpec(id: id, backend: .smb, mountPoint: "/Volumes/Files",
                                expectedSource: "//keeper@current.example.test/Files"),
                profile: .init(displayName: "Files", engine: .netFS, provider: .smb,
                               smb: SMBProfile(host: "current.example.test", share: "Files", account: "keeper")))
            let plan = try LegacyMigration.discover(home: home, current: existing)
            XCTAssertFalse(plan.canImport)
            XCTAssertTrue(plan.issues.contains(.unsupportedSettings))
            XCTAssertTrue(plan.issues.contains(.credentialReview))
            XCTAssertTrue(plan.issues.contains(.configurationConflict))
            XCTAssertTrue(plan.issues.contains(.imageIdentityNeedsReview))
            XCTAssertEqual(try plan.configuration.encoded(), try existing.encoded())
            XCTAssertFalse(String(decoding: try plan.configuration.encoded(), as: UTF8.self).contains("synthetic-password"))
        }
    }

    func testUnsafeLaunchAgentAndSymlinkAreNotDiscoveredAsOwnedConfiguration() throws {
        try withHome { home in
            try write(fixture("v1.conf"), "other.sh", in: home)
            let script = home.appendingPathComponent("Scripts/mount_manager.sh")
            try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: script, withDestinationURL: home.appendingPathComponent("other.sh"))
            // The product label alone cannot prove ownership of another command.
            let plist = try fixture("v1.plist").replacingOccurrences(of: "/Users/YOUR_USERNAME/Scripts/mount_manager.sh",
                                                                     with: "/bin/true")
            try write(plist, "Library/LaunchAgents/com.example.mountmanager.plist", in: home)
            let plan = try LegacyMigration.discover(home: home, current: empty)
            XCTAssertFalse(plan.hasLegacyConfiguration)
            XCTAssertFalse(plan.canImport)
            XCTAssertTrue(plan.issues.contains(.unsupportedSettings))
            XCTAssertTrue(plan.issues.contains(.unrecognizedLaunchAgent))
            XCTAssertEqual(plan.installations.first?.launchAgentLabels, [])
            XCTAssertFalse(plan.installations.first?.files.contains { $0.relativePath.hasSuffix("mount_manager.sh") } ?? true)
        }
    }

    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8)
    }

    private func withHome(_ body: (URL) throws -> Void) throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("lazymount-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    private func write(_ value: String, _ path: String, in home: URL) throws {
        let url = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.write(to: url, atomically: true, encoding: .utf8)
    }
}
