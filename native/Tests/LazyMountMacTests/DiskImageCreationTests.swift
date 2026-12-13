import Darwin
import Foundation
import XCTest
@testable import LazyMountMac

@MainActor
final class DiskImageCreationTests: XCTestCase {
    func testPlanRejectsInvalidPathsNamesAndUnalignedSizes() throws {
        let directory = "/private/tmp/lazymount-production-fixture-plan"
        let valid = DiskImageCreationPlan(destination: directory + "/Drive.sparsebundle",
                                          volumeName: "Drive", capacityBytes: 128 * 1024 * 1024)
        XCTAssertNoThrow(try valid.validate())
        XCTAssertThrowsError(try DiskImageCreationPlan(destination: directory + "/../Drive.sparsebundle",
                                                       volumeName: "Drive", capacityBytes: valid.capacityBytes).validate())
        XCTAssertThrowsError(try DiskImageCreationPlan(destination: valid.destination, volumeName: "-Drive",
                                                       capacityBytes: valid.capacityBytes).validate())
        XCTAssertThrowsError(try DiskImageCreationPlan(destination: valid.destination, volumeName: "Drive",
                                                       capacityBytes: valid.capacityBytes + 1).validate())
    }

    func testPublicationRejectsAmbiguousAndEscapingNames() throws {
        let root = "/Volumes/Fixture"
        XCTAssertEqual(try SMBImagePublication.relative(root + "/folder/Case.sparsebundle", under: root),
                       "folder/Case.sparsebundle")
        for tail in ["2/file", "/../file", "/./file", "/a:b", "/a\\b", "/a./file", "/a /file", "//file"] {
            XCTAssertThrowsError(try SMBImagePublication.relative(root + tail, under: root))
        }
    }

    func testUncertainLegacyJournalPinsConfigurationAndBacking() throws {
        let root = URL(fileURLWithPath: "/private/tmp/lazymount-production-fixture-\(UUID())", isDirectory: true)
        let state = try PrivateFiles.directory(root, create: true)
        defer { close(state); try? FileManager.default.removeItem(at: root) }
        let data = Data(#"{"phase":"prepared","destination":"a","staging":"b","backing":{"rawValue":"share"}}"#.utf8)
        try PrivateFiles.write(data, name: "disk-image-creation.json", in: state, replace: false)
        XCTAssertThrowsError(try ProductionMountBackend.withImageCreationIdle(in: root) { () })
        XCTAssertThrowsError(try DiskImageBuilder.verifyNoUnresolvedBackingUse([.init("share")], state: state))
        XCTAssertNoThrow(try DiskImageBuilder.verifyNoUnresolvedBackingUse([.init("other")], state: state))
    }

    func testCreatesDetachedImageAndNeverReplacesIt() async throws {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["LAZYMOUNT_APFS_CREATION_TEST"] == "1"
        else { throw XCTSkip("Opt in with LAZYMOUNT_APFS_CREATION_TEST=1") }
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            return XCTFail("The production I/O worker must be available to test image creation")
        }
        let root = URL(fileURLWithPath: "/private/tmp/lazymount-production-fixture-\(UUID().uuidString)",
                       isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let path = root.appendingPathComponent("Created Internally.sparsebundle", isDirectory: true).path
        defer {
            if (try? DiskImages.attached(path) == nil) == true,
               let files = try? FileManager.default.contentsOfDirectory(atPath: root.path),
               !files.contains(where: { $0.hasPrefix(".lazymount-image-stage-") }) {
                try? FileManager.default.removeItem(at: root)
            }
        }
        let plan = DiskImageCreationPlan(destination: path, volumeName: "LazyMount Image Creation",
                                         capacityBytes: 128 * 1024 * 1024)
        let configuration = NativeConfiguration(mounts: [], profiles: [:])
        let store = NativeConfigurationStore(directory: root)
        let revision = try store.commit(configuration, expectedRevision: store.load().revision).revision
        let authority = try ProductionAuthority(disposableDirectory: root)
        let backend = ProductionMountBackend(configuration: configuration, authority: authority,
                                             worker: WorkerProcess(executable: helper),
                                             stateDirectory: root, revision: revision)
        let receipt = try await backend.createDiskImage(plan)
        XCTAssertEqual(receipt.destination, path)
        XCTAssertEqual(receipt.capacityBytes, plan.capacityBytes)
        XCTAssertGreaterThan(receipt.backingAvailableBytes, receipt.capacityBytes)
        XCTAssertNil(try DiskImages.attached(path))
        var imageDirectory = stat()
        XCTAssertEqual(lstat(path, &imageDirectory), 0)
        do {
            _ = try await backend.createDiskImage(plan)
            XCTFail("Existing destination was overwritten")
        } catch {
            XCTAssertEqual(error as? ProductionBackendError, .unsafeTarget)
        }
        var retained = stat()
        XCTAssertEqual(lstat(path, &retained), 0)
        XCTAssertEqual(retained.st_ino, imageDirectory.st_ino)
        try DiskImages.attachOffline(path)
        guard let disk = try DiskImages.identity(path: path, pin: receipt.volumeUUID) else {
            return XCTFail("The published image did not have the recorded UUID")
        }
        XCTAssertNil(disk.mountPoint)
        XCTAssertEqual(disk.backend, "DiskImages2")
        try DiskImages.check(["eject", disk.wholeDisk])
        XCTAssertNil(try DiskImages.attached(path))
        #else
        throw XCTSkip("The creation fixture requires a debug build")
        #endif
    }
}
