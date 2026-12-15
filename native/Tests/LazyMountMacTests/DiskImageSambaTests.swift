import CryptoKit
import Darwin
import Foundation
import LazyMountCore
import XCTest
import LazyMountIPC
@testable import LazyMountRuntime
@testable import LazyMountMac

@MainActor
final class DiskImageSambaTests: XCTestCase {
    func testCreateWriteSyncAndRemountOnLoopbackSamba() async throws {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["LAZYMOUNT_SAMBA_FIXTURE_PORT"].flatMap(UInt16.init), port > 1024,
              let password = environment["LAZYMOUNT_SAMBA_FIXTURE_PASSWORD"], UUID(uuidString: password) != nil
        else { throw XCTSkip("Run native/scripts/test-samba-apfs.py to supply an isolated loopback fixture") }
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            return XCTFail("The production I/O worker must be available to test image creation")
        }
        let root = URL(fileURLWithPath: "/private/tmp/lazymount-production-fixture-\(UUID().uuidString)",
                       isDirectory: true)
        let sharePoint = root.appendingPathComponent("smb", isDirectory: true)
        let imagePoint = root.appendingPathComponent("apfs", isDirectory: true)
        let imagePath = sharePoint.appendingPathComponent("SMB Image.sparsebundle", isDirectory: true).path
        for directory in [root, sharePoint, imagePoint] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }

        let smb = SMBProfile(host: "127.0.0.1", port: port, share: "lazymountfixture", account: "lazymountfixture")
        let backingID = MountID("fixture-samba")
        let imageID = MountID("fixture-apfs")
        let source = "//lazymountfixture@127.0.0.1:\(port)/lazymountfixture"
        let share = MountSpec(id: backingID, backend: .smb, mountPoint: sharePoint.path, expectedSource: source)
        let shareProfile = StorageProfile(displayName: "Isolated Samba", engine: .netFS, provider: .smb, smb: smb)
        let configuration = NativeConfiguration(mounts: [share], profiles: [backingID.rawValue: shareProfile])
        let store = NativeConfigurationStore(directory: root)
        let initial = try store.commit(configuration, expectedRevision: store.load().revision)
        let authority = try ProductionAuthority(disposableDirectory: root)
        let worker = WorkerProcess(executable: helper)
        var pin: UUID?
        var stage = "connect"
        let started = ContinuousClock.now
        do {
            try await NetFSMounter.mount(url: XCTUnwrap(smb.url), point: sharePoint.path, account: smb.account,
                                        fixturePassword: password)
            var mounted = try await Self.verifiedShare(path: sharePoint.path, source: source)
            let probeFrom = sharePoint.appendingPathComponent("exclusive-rename-probe")
            let probeTo = sharePoint.appendingPathComponent("exclusive-rename-destination")
            try FileManager.default.createDirectory(at: probeFrom, withIntermediateDirectories: false)
            errno = 0
            let rename = renamex_np(probeFrom.path, probeTo.path, UInt32(RENAME_EXCL))
            let renameError = errno
            let shareFD = try LocalPath.openDirectory(sharePoint.path)
            errno = 0
            let sync = fsync(shareFD)
            let syncError = errno
            close(shareFD)
            try FileManager.default.removeItem(at: rename == 0 ? probeTo : probeFrom)
            print("SAMBA_APFS_EVIDENCE primitives exclusiveRename=\(rename) errno=\(renameError) directorySync=\(sync) errno=\(syncError)")
            stage = "collision"
            try await Self.checkCollision(smb: smb, point: sharePoint, password: password)
            stage = "create"
            let creation = ProductionMountBackend(configuration: configuration, authority: authority, worker: worker,
                                                   stateDirectory: root, revision: initial.revision)
            let plan = DiskImageCreationPlan(destination: imagePath, volumeName: "LazyMount Samba APFS",
                                             capacityBytes: 128 * 1024 * 1024, smbBacking: backingID)
            if environment["LAZYMOUNT_SAMBA_INTERRUPTION_TEST"] == "1" {
                let state = try PrivateFiles.directory(root, create: false)
                defer { close(state) }
                for (fault, phase) in [("exit-detached", "detached"), ("disconnect", "publishing"),
                                       ("exit-renamed", "publishing")] {
                    stage = fault
                    try PrivateFiles.write(Data(fault.utf8), name: "fixture-fault", in: state, replace: true)
                    do {
                        _ = try await creation.createDiskImage(plan)
                        return XCTFail("Injected interruption returned success")
                    } catch { XCTAssertEqual(error as? ProductionBackendError, .operationRecoveryRequired) }
                    let data = try XCTUnwrap(PrivateFiles.read("disk-image-creation.json", from: state))
                    let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    XCTAssertEqual(record["phase"] as? String, phase)
                    if fault == "disconnect" {
                        XCTAssertEqual(try PrivateFiles.read("fixture-transport", from: state), Data("interrupted".utf8))
                    }
                    XCTAssertThrowsError(try DiskImageBuilder.verifyNoUnresolvedBackingUse([backingID], state: state))
                    XCTAssertThrowsError(try ProductionMountBackend.withImageCreationIdle(in: root) { () })
                    let identity = try XCTUnwrap(record["image"] as? [String: Any])
                    let inode = try XCTUnwrap(identity["inode"] as? NSNumber)
                    let server = try SMBImagePublication(profile: smb, mountPoint: sharePoint.path, password: password)
                    try await server.client.connectShare(name: smb.share, encrypted: true)
                    let published = try await server.exists(imagePath, inode: inode.uint64Value)
                    try await server.client.disconnectShare(gracefully: true)
                    XCTAssertEqual(published, fault == "exit-renamed")
                    let unrelated = DiskImageCreationPlan(destination: imagePath + ".sparsebundle",
                                                          volumeName: "Unrelated", capacityBytes: plan.capacityBytes,
                                                          smbBacking: backingID)
                    do {
                        _ = try await creation.createDiskImage(unrelated)
                        return XCTFail("Unrelated transaction displaced an uncertain journal")
                    } catch { XCTAssertEqual(error as? ProductionBackendError, .operationRecoveryRequired) }
                    XCTAssertEqual(try PrivateFiles.read("disk-image-creation.json", from: state), data)
                    XCTAssertEqual(unlinkat(state, "fixture-fault", 0), 0)
                    print("SAMBA_APFS_EVIDENCE interruption=\(fault) phase=\(phase) scopeBlocked=true")
                }
                stage = "recover-renamed"
            }
            let receipt = try await creation.createDiskImage(plan)
            do {
                _ = try await creation.createDiskImage(plan)
                return XCTFail("Recreated published image")
            } catch { XCTAssertEqual(error as? ProductionBackendError, .unsafeTarget) }
            pin = receipt.volumeUUID
            XCTAssertGreaterThan(receipt.backingAvailableBytes, receipt.capacityBytes)
            XCTAssertNil(try DiskImages.attached(imagePath))
            var image = MountSpec(id: imageID, backend: .apfsImage, mountPoint: imagePoint.path,
                                  expectedSource: imagePath, expectedUUID: receipt.volumeUUID, dependencies: [backingID])
            let testForce = environment["LAZYMOUNT_FIXTURE_FORCE"] == "1"
            if testForce { image.recovery = .init(binding: image, forceDetach: true, repair: false) }
            let imageProfile = StorageProfile(displayName: "Samba APFS", engine: .diskImages2, provider: .local,
                                              composition: .apfsSparsebundle)
            let composed = try configuration.replacing(mount: image, profile: imageProfile)
            let saved = try store.commit(composed, expectedRevision: initial.revision)
            let backend = ProductionMountBackend(configuration: composed, authority: authority, worker: worker,
                                                  stateDirectory: root, revision: saved.revision)
            let coordinator = MountCoordinator(topology: try composed.requireOperational())
            let operations = MountOperations(coordinator: coordinator, backend: backend)
            stage = "attach"
            let attached = try await operations.perform(.mount, on: imageID)
            guard attached.observation.uuid == receipt.volumeUUID,
                  try DiskImages.identity(path: imagePath, pin: receipt.volumeUUID)?.mountPoint == imagePoint.path
            else { throw ProductionBackendError.identityChanged }
            stage = "write-and-sync"
            let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 * 73 + 19) })
            let file = imagePoint.appendingPathComponent("fixture.bin")
            try payload.write(to: file, options: .withoutOverwriting)
            try Self.fullSync(file)
            XCTAssertEqual(attached.observation.writeProbe, .passed)
            if let marker = environment["LAZYMOUNT_SAMBA_DROP_MARKER"] {
                // Recreate boot after losing an attached device, with both journals
                // still recording a failed automatic remount. No harness mount follows.
                stage = "lost-attachment"
                _ = try await operations.perform(.normalUnmount, on: imageID)
                XCTAssertNil(try DiskImages.attached(imagePath))
                let pending = RuntimeOperation(mount: imageID, mutation: .normalRemount, manual: false)
                let intent: [String: Any] = ["operation": pending.id.uuidString,
                    "mount": ["rawValue": imageID.rawValue], "action": pending.mutation.rawValue,
                    "phase": "blocked", "updatedAt": Date().timeIntervalSinceReferenceDate,
                    "configurationRevision": saved.revision]
                let storage = try PrivateFiles.directory(root, create: false)
                defer { close(storage) }
                try PrivateFiles.write(JSONSerialization.data(withJSONObject: intent),
                                       name: "operation-\(imageID.rawValue).json", in: storage, replace: true)
                var journal = RuntimeJournal()
                journal.pending = [pending]
                var stalled = RecoverySchedule()
                stalled.recordFailure(.unknown, now: Date(), cooldown: 300, jitter: 0)
                journal.recovery[imageID.rawValue] = stalled
                journal.freshActivation = true
                journal.activationRevision = saved.revision
                try RuntimeJournalFile(directory: root).save(journal)
                let runtime = try StorageRuntime(directory: root, authorityProvider: { authority }, worker: worker)
                await runtime.start(requestedActive: true)
                await runtime.signal(.wake)
                func waitForHealthy(after: Date, requireRecovery: Bool) async throws {
                    for tick in 0..<150 {
                        try await Task.sleep(for: .seconds(1))
                        guard let status = await runtime.request(.status).status else { continue }
                        let row = status.mounts.first { $0.id == imageID }
                        let verified = status.activity.filter {
                            $0.timestamp >= after && $0.message == "operationVerified" && $0.automatic == true
                        }
                        if tick % 10 == 0 {
                            print("SAMBA_APFS_EVIDENCE tick=\(tick) health=\(String(describing: row?.health)) events=\(status.activity.prefix(5).map(\.message))")
                        }
                        if row?.health == .healthy, row?.observation.uuid == pin, row?.observation.writeProbe == .passed,
                           status.activeOperations.isEmpty, !requireRecovery || verified.contains(where: { $0.mount == imageID }) {
                            print("SAMBA_APFS_EVIDENCE autonomous=\(requireRecovery) verified=\(verified.compactMap { $0.mount?.rawValue })")
                            return
                        }
                    }
                    throw POSIXError(.ETIMEDOUT)
                }
                do {
                    try await waitForHealthy(after: pending.startedAt, requireRecovery: true)
                    let boot = await runtime.request(.status).status
                    XCTAssertTrue(boot?.activity.contains { $0.mount == imageID && $0.message == "journalReconciled" } == true)
                    XCTAssertEqual(try Data(contentsOf: file), payload)
                    print("SAMBA_APFS_EVIDENCE staleJournal=simulated absentImage=real startupAttach=runtime readback=passed")
                    stage = "mounted-einval"
                    let faultTime = Date()
                    let state = try PrivateFiles.directory(root, create: false)
                    defer { close(state) }
                    try PrivateFiles.write(Data([1]), name: "fixture-refuse-eject", in: state, replace: false)
                    try PrivateFiles.write(Data(receipt.volumeUUID.uuidString.utf8), name: "fixture-einval", in: state, replace: false)
                    await runtime.signal(.wake)
                    try await waitForHealthy(after: faultTime, requireRecovery: true)
                    let recovered = await runtime.request(.status).status
                    let attempts = recovered?.activity.filter { $0.mount == imageID && $0.timestamp >= faultTime &&
                        $0.message == "operationVerified" }
                    let refusals = recovered?.activity.filter { $0.mount == imageID && $0.timestamp >= faultTime &&
                        $0.message == "ordinaryReleaseFailed" && $0.automatic == true }
                    XCTAssertNil(try PrivateFiles.read("fixture-refuse-eject", from: state))
                    XCTAssertEqual(refusals?.count, testForce ? 0 : 1)
                    if !testForce {
                        XCTAssertGreaterThanOrEqual(try XCTUnwrap(attempts?.first).timestamp.timeIntervalSince(
                            try XCTUnwrap(refusals?.first).timestamp), 5)
                    }
                    XCTAssertEqual(attempts?.count, 1)
                    XCTAssertEqual(attempts?.first?.cause, .invalidArgument)
                    XCTAssertEqual(attempts?.first?.automatic, true)
                    XCTAssertNil(try PrivateFiles.read("fixture-einval", from: state))
                    XCTAssertEqual(try Data(contentsOf: file), payload)
                    let release = testForce ? "forcedDetach" : "normalEject"
                    print("SAMBA_APFS_EVIDENCE mountedEINVAL=simulated firstEjectRefusal=simulated \(release)=real remount=runtime")
                    // Match RuntimeMain. From here on, only native events and the
                    // normal reconciliation timer can trigger automatic recovery.
                    let sourceEvents = NativeEvents()
                    sourceEvents.start()
                    let events = Task {
                        for await event in sourceEvents.events { await runtime.signal(event) }
                    }
                    defer { events.cancel(); sourceEvents.stop() }
                    for cycle in 0..<(environment["LAZYMOUNT_RESTART_FIXTURE"] == "1" ? 3 : 1) {
                        stage = "mounted-disconnect"
                        let start = Date()
                        try Data().write(to: URL(fileURLWithPath: cycle == 0 ? marker : marker + String(cycle)), options: .withoutOverwriting)
                        let ready = (cycle == 0 ? marker : marker + String(cycle)) + ".up"
                        for _ in 0..<300 where !FileManager.default.fileExists(atPath: ready) {
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        guard FileManager.default.fileExists(atPath: ready) else { throw POSIXError(.ETIMEDOUT) }
                        try await waitForHealthy(after: start, requireRecovery: true)
                        mounted = try await Self.verifiedShare(path: sharePoint.path, source: source)
                        guard try DiskImages.identity(path: imagePath, pin: receipt.volumeUUID)?.mountPoint == imagePoint.path else { throw ProductionBackendError.identityChanged }
                        let check = imagePoint.appendingPathComponent(UUID().uuidString)
                        let newData = Data(UUID().uuidString.utf8)
                        try newData.write(to: check, options: .withoutOverwriting)
                        try Self.fullSync(check)
                        XCTAssertEqual(try Data(contentsOf: check), newData)
                        try FileManager.default.removeItem(at: check)
                        guard try Data(contentsOf: file) == payload else { throw POSIXError(.EIO) }
                        print("SAMBA_APFS_EVIDENCE reconnect=runtime readback=passed events=native elapsed=\(Date().timeIntervalSince(start))")
                    }
                } catch {
                    await runtime.shutdown()
                    throw error
                }
                await runtime.shutdown()
            }
            stage = "normal-eject"
            _ = try await operations.perform(.normalUnmount, on: imageID)
            XCTAssertNil(try DiskImages.attached(imagePath))
            stage = "reattach-and-readback"
            let resumed = try await operations.perform(.mount, on: imageID)
            guard resumed.observation.uuid == receipt.volumeUUID,
                  try DiskImages.identity(path: imagePath, pin: receipt.volumeUUID)?.mountPoint == imagePoint.path
            else { throw ProductionBackendError.identityChanged }
            let persisted = try Data(contentsOf: file)
            XCTAssertEqual(SHA256.hash(data: payload), SHA256.hash(data: persisted))
            let digest = SHA256.hash(data: persisted).map { String(format: "%02x", $0) }.joined()
            stage = "cleanup"
            _ = try await operations.perform(.normalUnmount, on: imageID)
            XCTAssertNil(try DiskImages.attached(imagePath))
            let rechecked = try await Self.verifiedShare(path: sharePoint.path, source: source)
            XCTAssertEqual(mounted.filesystemID, rechecked.filesystemID)
            try await ProductionWorker.normalUnmount(rechecked)
            try FileManager.default.removeItem(at: root)
            print("SAMBA_APFS_EVIDENCE completed fullSync=passed postRemountSHA256=\(digest) bytes=\(persisted.count) elapsed=\(started.duration(to: .now))")
        } catch {
            print("SAMBA_APFS_EVIDENCE stage=\(stage) failure=\(String(describing: error))")
            if let data = try? Data(contentsOf: root.appendingPathComponent("disk-image-creation.json")),
               let journal = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let phase = journal["phase"] as? String {
                print("SAMBA_APFS_EVIDENCE creationJournalPhase=\(phase)")
                if let staging = journal["staging"] as? String,
                   let names = try? FileManager.default.contentsOfDirectory(atPath: staging + "/volume.sparsebundle") {
                    print("SAMBA_APFS_EVIDENCE generatedBundleEntries=\(names.sorted().joined(separator: ","))")
                }
            }
            // Stop only mounts created by the fixture, using ordinary eject
            // and unmount. If their identity is uncertain, preserve the
            // directory and keep the loopback server running for review.
            if let pin, let disk = try? DiskImages.identity(path: imagePath, pin: pin), disk.backend == "DiskImages2" {
                try? DiskImages.check(["eject", disk.wholeDisk])
            }
            if await Self.cleanupSafe(imagePath: imagePath, root: root, sharePoint: sharePoint.path) {
                if let share = try? await Self.verifiedShare(path: sharePoint.path, source: source) {
                    try? await ProductionWorker.normalUnmount(share)
                }
                if let inventory = try? await NativeInventory().capture(),
                   !inventory.mounts.contains(where: { $0.mountPoint.hasPrefix(root.path + "/") }) {
                    try? FileManager.default.removeItem(at: root)
                    print("SAMBA_APFS_EVIDENCE cleanup=completed")
                }
            }
            throw error
        }
        #else
        throw XCTSkip("The Samba APFS fixture requires a debug build")
        #endif
    }

    private static func checkCollision(smb: SMBProfile, point: URL, password: String) async throws {
        let session = try SMBImagePublication(profile: smb, mountPoint: point.path, password: password)
        try await session.client.connectShare(name: smb.share, encrypted: true)
        let from = point.appendingPathComponent("source.sparsebundle").path
        let target = point.appendingPathComponent("occupied.sparsebundle").path
        guard mkdir(from, 0o700) == 0, mkdir(target, 0o700) == 0 else { throw LocalPath.error() }
        var a = stat(), b = stat()
        guard lstat(from, &a) == 0, lstat(target, &b) == 0, a.st_ino != b.st_ino else {
            throw ProductionBackendError.identityChanged
        }
        // Exercise the server primitive directly, bypassing the preflight.
        try await session.verify(from, inode: a.st_ino)
        try await session.verify(target, inode: b.st_ino)
        do {
            try await session.rename(from, to: target, inode: a.st_ino)
            XCTFail("Replaced an existing empty directory")
        } catch {
            try await session.verify(from, inode: a.st_ino)
            try await session.verify(target, inode: b.st_ino)
        }
        try await session.client.disconnectShare(gracefully: true)
        print("SAMBA_APFS_EVIDENCE serverNoReplace=passed")
    }

    private static func verifiedShare(path: String, source: String) async throws -> NativeMount {
        let rows = try await NativeInventory().capture().mounts.filter { $0.mountPoint == path }
        guard rows.count == 1, let share = rows.first, share.filesystem == "smbfs", !share.isReadOnly,
              SMBIdentity.equivalent(share.source, source)
        else { throw ProductionBackendError.identityChanged }
        return share
    }

    private static func fullSync(_ file: URL) throws {
        let fd = open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalPath.error() }
        defer { close(fd) }
        guard fsync(fd) == 0, fcntl(fd, F_FULLFSYNC) == 0 else { throw LocalPath.error() }
    }

    private static func cleanupSafe(imagePath: String, root: URL, sharePoint: String) async -> Bool {
        guard let attachments = try? DiskImages.plist(DiskImages.hdiutil, ["info", "-plist"])["images"] as? [[String: Any]],
              !attachments.contains(where: { ($0["image-path"] as? String)?.hasPrefix(root.path + "/") == true }),
              let inventory = try? await NativeInventory().capture(),
              !inventory.mounts.contains(where: { $0.mountPoint.hasPrefix(root.path + "/") && $0.mountPoint != sharePoint })
        else { return false }
        return true
    }
}
