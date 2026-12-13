import Darwin
import Foundation
import XCTest
@testable import LazyMountMac

@MainActor
final class RcloneDependenciesTests: XCTestCase {
    let protectedFlags = Data("  --rc   Enable remote control\n  --rc-addr Address\n  --rc-htpasswd File\n".utf8)

    func testHomebrewCommandEvidenceDoesNotImplyFUSE() throws {
        let version = Data("rclone v1.72.1\n- os/type: darwin\n- os/arch: arm64 (ARMv8 compatible)\n".utf8)
        let help = Data("Available Commands:\n  config     Configure rclone.\n  nfsmount   Mount as a filesystem.\n".utf8)
        let result = try RcloneDependencies.decode(entry: "/opt/homebrew/bin/rclone",
                                                    executable: "/opt/homebrew/Cellar/rclone/1.72.1/bin/rclone",
                                                    version: version, help: help, rc: protectedFlags, selected: false)
        XCTAssertEqual(result.origin, .homebrew)
        XCTAssertEqual(result.entry, "/opt/homebrew/bin/rclone")
        XCTAssertEqual(result.architecture, "arm64")
        XCTAssertTrue(result.supports(.rcloneNFS))
        XCTAssertFalse(result.supports(.rcloneFUSE))
    }

    func testVersionAloneDoesNotRejectWorkingCommands() throws {
        let help = Data("Available Commands:\n  mount      Mount.\n  nfsmount   Mount.\n".utf8)
        let old = Data("rclone v1.70.0\n- os/type: darwin\n- os/arch: amd64\n".utf8)
        let result = try RcloneDependencies.decode(executable: "/opt/local/bin/rclone",
                                                    version: old, help: help, rc: protectedFlags, selected: false)
        XCTAssertEqual(result.origin, .macPortsPrefix)
        XCTAssertTrue(result.hasFUSEMount)
        XCTAssertTrue(result.supports(.rcloneNFS))
        let linux = Data("rclone v1.72.1\n- os/type: linux\n- os/arch: arm64\n".utf8)
        XCTAssertThrowsError(try RcloneDependencies.decode(executable: "/usr/local/bin/rclone",
                                                          version: linux, help: help, rc: protectedFlags, selected: false))
        let missing = try RcloneDependencies.decode(executable: "/opt/local/bin/rclone", version: old,
                                                     help: help, rc: Data(), selected: false)
        XCTAssertFalse(missing.supports(.rcloneNFS))
    }

    func testArchiveChecksumFailureAndExistingToolPreserveDestination() async throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bad = root.appendingPathComponent("vendor.zip")
        let target = root.appendingPathComponent("rclone")
        try Data("damaged archive".utf8).write(to: bad)
        do {
            _ = try await RcloneDependencies.installVerifiedArchive(bad, in: root)
            XCTFail("Unverified archive was installed")
        } catch {
            XCTAssertEqual(error as? SharedDependencyError, .checksumMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["vendor.zip"])
        let previous = Data("existing shared tool".utf8)
        try previous.write(to: target)
        do {
            _ = try await RcloneDependencies.installVerifiedArchive(bad, in: root)
            XCTFail("Existing destination was overwritten")
        } catch {
            XCTAssertEqual(error as? SharedDependencyError, .destinationOccupied)
        }
        XCTAssertEqual(try Data(contentsOf: target), previous)
        XCTAssertEqual(chmod(root.path, 0o777), 0)
        defer { _ = chmod(root.path, 0o700) }
        do {
            _ = try await RcloneDependencies.installVerifiedArchive(bad, in: root)
            XCTFail("An unsafe destination was accepted")
        } catch {
            XCTAssertEqual(error as? SharedDependencyError, .unsafeDestination)
        }
    }

    func testVerifiedReleaseInstallsAndExecutesFromEmptyDirectory() async throws {
        guard let source = ProcessInfo.processInfo.environment["LAZYMOUNT_SIGNED_RCLONE_ARCHIVE"]
        else { throw XCTSkip("Set LAZYMOUNT_SIGNED_RCLONE_ARCHIVE to the pinned platform ZIP.") }
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = try await RcloneDependencies.installVerifiedArchive(URL(fileURLWithPath: source), in: root)
        XCTAssertEqual(installed.origin, .officialRelease)
        XCTAssertTrue(installed.supports(.rcloneNFS))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["rclone"])
        let effective = try await RcloneDependencies.inspect(installed.executable)
        XCTAssertEqual(effective, installed)
    }

    func testSharedSymlinkKeepsEntryAcrossBinaryReplacement() async throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appendingPathComponent("rclone")
        for version in ["1.72.1", "1.73.0"] {
            let binary = root.appendingPathComponent(version)
            let tool = """
            #!/bin/sh
            case "$1 $2" in
            'version --config') printf '%s\\n' 'rclone v\(version)' '- os/type: darwin' '- os/arch: arm64';;
            'help flags') printf '%s\\n' '  --rc' '  --rc-addr' '  --rc-htpasswd';;
            'help --config') printf '%s\\n' '  nfsmount';;
            *) exit 2;;
            esac

            """
            try tool.write(to: binary, atomically: true, encoding: .utf8)
            XCTAssertEqual(chmod(binary.path, 0o700), 0)
            let next = root.appendingPathComponent("next")
            try FileManager.default.createSymbolicLink(at: next, withDestinationURL: binary)
            XCTAssertEqual(rename(next.path, shared.path), 0)
            let detected = try await RcloneDependencies.inspect(shared.path, selected: true)
            XCTAssertEqual(detected.entry, shared.path)
            XCTAssertEqual(detected.executable, binary.path)
            XCTAssertEqual(detected.version, version)
            XCTAssertTrue(detected.supports(.rcloneNFS))
        }
    }

    private func fixtureDirectory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/lm-rclone-install-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        return root
    }
}
