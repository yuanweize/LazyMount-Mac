import Foundation
import CryptoKit
import Darwin
import Security
import XCTest
@testable import LazyMountMac
@testable import LazyMountRuntime
import LazyMountIPC
import LazyMountCore

private actor FailedImageBackend: MountOperationBackend {
    let image: MountSpec
    var first = true

    init(_ image: MountSpec) { self.image = image }

    func observe(_ id: MountID) async throws -> Observation {
        defer { first = false }
        return Observation(presence: .mounted, filesystem: "apfs", source: "/dev/fixture",
                           uuid: image.expectedUUID, verifiedImageIdentity: image.expectedSource,
                           probe: .passed, failure: first ? .invalidArgument : .none,
                           filesystemID: FilesystemID(1, 2), backendVersion: "DiskImages2",
                           writeProbe: first ? .failed : .passed)
    }

    nonisolated func execute(_ lease: OperationLease, expected: Observation) -> AsyncStream<MutationProgress> {
        AsyncStream { $0.finish() }
    }
}

@MainActor
final class ProductionBackendTests: XCTestCase {
    func testFirstAidRequiresOfflineDeviceAndConfirmedStructuralError() {
        let report = "Performing fsck_apfs -n -x /dev/rdisk87s1\nerror: invalid object\nFile system check exit code is 8"
        XCTAssertTrue(ProductionWorker.confirmedOfflineDamage(report, volume: "disk87s1"))
        XCTAssertFalse(ProductionWorker.confirmedOfflineDamage(report, volume: "disk8s1"))
        for other in ["0", "\nUsing live mode", "\nI/O error", "\nNo space left on device", "\nDevice busy",
                      "\nerror: failed to read container superblock", "\nThe volume with UUID 00000000-0000-0000-0000-000000000000 could not be verified completely."] {
            XCTAssertFalse(ProductionWorker.confirmedOfflineDamage(report + other, volume: "disk87s1"))
        }
    }

    func testFailedWriteSurvivesReadUntilWakeRevalidates() async throws {
        let id = MountID("fixture-image")
        let image = MountSpec(id: id, backend: .apfsImage, mountPoint: "/Volumes/FixtureImage",
                              expectedSource: "/private/tmp/Fixture.sparsebundle", expectedUUID: UUID())
        let config = NativeConfiguration(mounts: [image])
        let monitor = try StorageMonitor(configuration: config, backend: FailedImageBackend(image))
        var stream = monitor.updates.makeAsyncIterator()
        for event in [NativeEvent.manual, .manual, .wake, .networkChanged, .retryProbe] {
            await monitor.requestRefresh(event)
            while let snapshot = await stream.next() {
                if snapshot.refreshing { continue }
                let row = try XCTUnwrap(snapshot.configuredMounts.first)
                XCTAssertEqual(row.health, event != .manual ? .healthy : .blocked)
                XCTAssertEqual(row.observation.failure, event != .manual ? .none : .invalidArgument)
                break
            }
        }
        await monitor.stop()
    }

    func testImageFailuresAndSessionCounters() throws {
        for (code, failure) in [(POSIXErrorCode.EINVAL, FailureKind.invalidArgument), (.EIO, .io),
                                (.ESTALE, .staleHandle), (.ENOSPC, .capacity), (.EDQUOT, .capacity),
                                (.ETIMEDOUT, .timeout), (.EROFS, .permission)] {
            XCTAssertEqual(LocalPath.failure(POSIXError(code)), failure)
        }
        XCTAssertEqual(SMBSession.reconnectCount("  SESSION_RECONNECT_TIME  2026\n SESSION_RECONNECT_COUNT  2\n"), 2)
        XCTAssertNil(SMBSession.reconnectCount("SESSION_RECONNECT_COUNT unavailable"))
        XCTAssertNil(SMBSession.reconnectCount(""))
    }

    func testWriteProbeRejectsFallbackAndReadOnlyBeforeCreation() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fd = try LocalPath.openDirectory(root.path)
        defer { close(fd) }
        let current = try LocalPath.filesystemID(fd)
        for readOnly in [true, false] {
            let mount = NativeMount(mountPoint: root.path, filesystem: "apfs", source: "fixture",
                                    filesystemID: readOnly ? current : FilesystemID(-1, -1),
                                    isLocal: true, isReadOnly: readOnly)
            XCTAssertThrowsError(try ImageWriteProbe.check(mount, deadline: 0)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .ETIMEDOUT)
            }
            XCTAssertThrowsError(try ImageWriteProbe.check(mount)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, readOnly ? .EROFS : .ESTALE)
            }
            XCTAssertTrue(try LocalPath.isEmpty(fd))
        }
    }

    func testSMBIdentityComparesHostPortAccountAndShare() {
        let expected = "//alice@storage.example.invalid/Work%20Share"
        XCTAssertTrue(SMBIdentity.equivalent("//alice:@STORAGE.example.invalid:445/Work%20Share", expected))
        for different in ["//alice@storage.example.invalid:446/Work%20Share",
                          "//bob@storage.example.invalid/Work%20Share",
                          "//alice@other.example.invalid/Work%20Share",
                          "//alice@storage.example.invalid/Other", "//alice:secret@storage.example.invalid/Work%20Share",
                          "//alice@storage.example.invalid/Work%20Share?unused=true"] {
            XCTAssertFalse(SMBIdentity.equivalent(different, expected))
        }
    }

    func testCredentialMountpointAndRecoveryMarkerUseSeparateDirectories() throws {
        let state = try makeRoot()
        defer { try? FileManager.default.removeItem(at: state) }
        let descriptor = try PrivateFiles.directory(state, create: false)
        defer { close(descriptor) }
        let id = MountID("fixture")
        let location = try SMBPreflightLocation.prepare(id: id, revision: "fixture", state: descriptor)
        defer { location.closeRoot() }
        XCTAssertTrue(location.path.hasPrefix("/private/tmp/lazymount-smb-session."))
        try location.verifyEmpty()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: state.path)
            .contains(where: SMBPreflightLocation.isMarker))
        XCTAssertThrowsError(try SMBPreflightLocation.prepare(id: id, revision: "fixture", state: descriptor))
        try location.finish(state: descriptor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: state.path)
            .contains(where: SMBPreflightLocation.isMarker))
    }

    func testNetFSLocalPermissionDenialIsNotPasswordRejection() {
        XCTAssertEqual(ProductionWorker.classify(NetFSError(status: EPERM)), .permissionDenied)
        XCTAssertEqual(ProductionWorker.classify(NetFSError(status: EAUTH)), .authenticationUnavailable)
    }

    func testKeychainApprovalIsNotReportedAsCredentialFailure() {
        XCTAssertEqual(ProductionWorker.classify(NetFSError(status: errSecInteractionNotAllowed)),
                       .keychainAuthorizationRequired)
        XCTAssertEqual(ProductionWorker.classify(NetFSError(status: errSecAuthFailed)),
                       .keychainAuthorizationRequired)
        XCTAssertEqual(ProductionWorker.classify(NetFSError(status: errSecItemNotFound)),
                       .authenticationUnavailable)
    }

    func testInternetPasswordPrefersExactShareAndNonDefaultPortInDisposableKeychain() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let unlock = Array(UUID().uuidString.utf8)
        let path = root.appendingPathComponent("test.keychain").path
        var item: SecKeychain?
        let status = path.withCString { path in
            unlock.withUnsafeBytes { bytes in
                SecKeychainCreate(path, UInt32(bytes.count), bytes.baseAddress, false, nil, &item)
            }
        }
        XCTAssertEqual(status, errSecSuccess)
        guard let item else { return }
        defer { SecKeychainDelete(item) }
        let secret = UUID().uuidString
        let host = "host.invalid", account = "test-user"
        for (port, share, value) in [(0, "", UUID().uuidString), (445, "/Share", UUID().uuidString),
                                     (4445, "/Share", secret), (4445, "/Other", UUID().uuidString)] {
            let status = SecItemAdd([
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: host,
                kSecAttrProtocol as String: kSecAttrProtocolSMB,
                kSecAttrPort as String: port,
                kSecAttrPath as String: share,
                kSecAttrAccount as String: account,
                kSecValueData as String: Data(value.utf8),
                kSecUseKeychain as String: item
            ] as CFDictionary, nil)
            XCTAssertEqual(status, errSecSuccess)
        }
        let found = try Keychain.smbPassword(host: host, port: 4445, share: "Share", account: account, searchList: [item])
        XCTAssertTrue(found == secret)
        XCTAssertThrowsError(try Keychain.smbPassword(host: host, port: 4446, share: "Share", account: account,
                                                      searchList: [item]))
    }

    func testProvisionedSMBSecretCanBeReadByBackgroundWorker() async throws {
        guard ProcessInfo.processInfo.environment["LAZYMOUNT_SMB_ACL_FIXTURE"] == "1"
        else { throw XCTSkip("Opt in to one synthetic login Keychain item with LAZYMOUNT_SMB_ACL_FIXTURE=1") }
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")
        let original = SMBProfile(host: "fixture.invalid", share: "Share", account: "fixture")
        let worker = WorkerProcess(executable: executable)
        let id = MountID("fixture-credential")
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let spec = MountSpec(id: id, backend: .smb, mountPoint: "/Volumes/FixtureCredential",
                             expectedSource: "//fixture@fixture.invalid/Share")
        let profile = StorageProfile(displayName: "Disposable fixture", engine: .netFS, provider: .smb, smb: original)
        let otherShare = SMBProfile(host: original.host, share: "Different", account: original.account)
        let other = StorageProfile(displayName: "Different share", engine: .netFS, provider: .smb, smb: otherShare)
        let reference = try await SMBCredentialProvisioning.prepare(for: original, password: UUID().uuidString, worker: worker)
        do {
            let bound = try XCTUnwrap(profile.withSMBCredential(reference))
            XCTAssertNil(other.withSMBCredential(reference))
            let config = NativeConfiguration(mounts: [spec], profiles: [id.rawValue: bound])
            let store = NativeConfigurationStore(directory: root)
            let committed = try store.commit(config, expectedRevision: store.load().revision)
            let request = ProductionRead(id: id, revision: committed.revision, directory: root.path)
            var received = false
            for await event in worker.run(.credentialAvailability(request), timeout: .seconds(5), reply: IOReply.self) {
                switch event {
                case .timedOut: XCTFail("The background check did not exit promptly")
                case .exited(let result):
                    let reply = try XCTUnwrap(result.get().production)
                    XCTAssertNil(reply.error)
                    received = true
                }
            }
            XCTAssertTrue(received)
        } catch {
            await SMBCredentialProvisioning.forgetUncommitted(reference, worker: worker)
            throw error
        }
        await SMBCredentialProvisioning.forgetUncommitted(reference, worker: worker)
    }

    func testProductionWorkerLineageAndLocalAPFSRemount() async throws {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["LAZYMOUNT_PRODUCTION_APFS_TEST"] == "1"
        else { throw XCTSkip("Opt in with LAZYMOUNT_PRODUCTION_APFS_TEST=1") }
        let ios = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")
        guard FileManager.default.isExecutableFile(atPath: ios.path) else {
            throw XCTSkip("Build lazymount-io before the integration")
        }
        let executable = WorkerProcess(executable: ios)
        let help = try ToolProcess.run(DiskImages.diskutil, ["image", "attach", "--help"])
        guard help.status == 0, String(decoding: help.stdout, as: UTF8.self).contains("--noMount")
        else { throw XCTSkip("The host does not expose the DiskImages2 attach interface") }
        let root = try makeRoot()
        let path = root.appendingPathComponent("proof.sparsebundle").path
        let point = root.appendingPathComponent("volume").path
        let file = URL(fileURLWithPath: point).appendingPathComponent("integrity.payload")
        let name = "LazyMount-Production-" + UUID().uuidString.prefix(8)
        try FileManager.default.createDirectory(atPath: point, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        var pin: UUID?
        defer {
            // Recover only the known disposable image if a test assertion aborts.
            if let pin, let identity = try? DiskImages.identity(path: path, pin: pin),
               identity.mountPoint == nil || identity.mountPoint == point {
                try? DiskImages.check(["eject", identity.wholeDisk])
            }
            do {
                if try DiskImages.attached(path) == nil {
                    try FileManager.default.removeItem(at: root)
                }
            } catch {
                // Leave the disposable image intact if the OS state is unknown.
            }
        }
        _ = try DiskImages.plist(DiskImages.diskutil, ["image", "create", "--plist", "blank",
                "--size", "128m", "--fs", "APFS", "--volumeName", String(name), path])
        try DiskImages.attachOffline(path)
        let created = try XCTUnwrap(DiskImages.identity(path: path, pin: nil))
        pin = created.uuid
        XCTAssertEqual(created.backend, "DiskImages2")
        try DiskImages.check(["eject", created.wholeDisk])

        let target = MountID("integration-apfs")
        var spec = MountSpec(id: target, backend: .apfsImage, mountPoint: point,
                             expectedSource: path, expectedUUID: created.uuid)
        let force = ProcessInfo.processInfo.environment["LAZYMOUNT_FIXTURE_FORCE"] == "1"
        if force {
            spec.recovery = try XCTUnwrap(.init(binding: spec, forceDetach: true, repair: false))
        }
        let profile = StorageProfile(displayName: "Disposable APFS", engine: .diskImages2, provider: .local,
                                     composition: .apfsSparsebundle)
        let config = NativeConfiguration(mounts: [spec], profiles: [target.rawValue: profile])
        let store = NativeConfigurationStore(directory: root)
        let commit = try store.commit(config, expectedRevision: store.load().revision)
        let unfinishedPreflight = root.appendingPathComponent("smb-credential-fixture.preflight", isDirectory: true)
        try FileManager.default.createDirectory(at: unfinishedPreflight, withIntermediateDirectories: false)
        XCTAssertThrowsError(try ProductionAuthority(disposableDirectory: root)) { error in
            XCTAssertEqual(error as? ProductionBackendError, .operationRecoveryRequired)
        }
        try FileManager.default.removeItem(at: unfinishedPreflight)
        let authority = try ProductionAuthority(disposableDirectory: root)
        XCTAssertThrowsError(try ProductionAuthority(disposableDirectory: root))
        let backend = ProductionMountBackend(configuration: config, authority: authority, worker: executable,
                                             stateDirectory: root, revision: commit.revision)
        let read = ProductionRead(id: target, revision: commit.revision, directory: root.path)
        let untrusted = ProductionMutation(read: read, operation: "mount", operationID: UUID(),
                                           expectedID: nil, writer: authority.writerProof)
        for await event in executable.run(IORequest.productionMutation(untrusted), timeout: .seconds(3),
                                          reply: IOReply.self) {
            if case .exited(let result) = event {
                XCTAssertEqual(try result.get().production?.error, .unauthorized)
            }
        }
        let state = MountCoordinator(topology: try config.requireOperational())
        let operations = MountOperations(coordinator: state, backend: backend)
        let mounted = try await operations.perform(.mount, on: target)
        XCTAssertEqual(mounted.observation.uuid, pin)
        XCTAssertEqual(mounted.observation.writeProbe, .passed)
        XCTAssertEqual(mounted.health, .healthy)
        let readonly = try await backend.observe(target)
        XCTAssertNil(readonly.writeProbe)
        let probe = try await backend.monitor(target)
        XCTAssertEqual(probe.writeProbe, .passed)
        XCTAssertEqual(probe.writeBack, .unknown)
        let unowned = ProductionMountBackend(configuration: config, worker: executable, stateDirectory: root,
                                             revision: commit.revision)
        let passive = try await unowned.monitor(target)
        XCTAssertNil(passive.writeProbe)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: point).contains {
            $0.hasPrefix(".lazymount-check-")
        })
        let inspection = try await executable.inspectAttachedImage(at: path)
        XCTAssertEqual(inspection?.uuid, pin)
        XCTAssertEqual(inspection?.backend, "DiskImages2")

        // Simulate exit after the OS mount succeeded and before the worker
        // persisted its acknowledgement. No OS mutation is part of recovery.
        let interrupted = UUID()
        let journalName = "operation-\(target.rawValue).json"
        let directory = try PrivateFiles.directory(root, create: false)
        defer { close(directory) }
        let journal: [String: Any] = ["operation": interrupted.uuidString, "mount": ["rawValue": target.rawValue],
                                     "action": "mount", "phase": "running", "updatedAt": 0,
                                     "configurationRevision": commit.revision]
        var blocked = journal
        blocked["phase"] = "blocked"
        let blockedBytes = try JSONSerialization.data(withJSONObject: blocked)
        try PrivateFiles.write(blockedBytes, name: journalName, in: directory, replace: true)
        let denied = await backend.reconcile(target, mutation: .normalUnmount, operationID: interrupted)
        XCTAssertEqual(denied, .unresolved)
        XCTAssertEqual(try PrivateFiles.read(journalName, from: directory), blockedBytes)
        let reconciled = await backend.reconcile(target, mutation: .mount, operationID: interrupted)
        XCTAssertEqual(reconciled, .confirmed)
        XCTAssertNil(try backend.interrupted(target))
        try PrivateFiles.write(JSONSerialization.data(withJSONObject: journal), name: journalName,
                               in: directory, replace: true)
        let unrelated = await backend.reconcile(target, mutation: .mount, operationID: UUID())
        XCTAssertEqual(unrelated, .unresolved)
        let recovered = await backend.reconcile(target, mutation: .mount, operationID: interrupted)
        XCTAssertEqual(recovered, .confirmed)

        let payload = Data(repeating: 0x7C, count: 4096)
        try payload.write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        let fullSync = fcntl(handle.fileDescriptor, F_FULLFSYNC)
        XCTAssertEqual(fullSync, 0)
        do {
            _ = try await operations.perform(.normalUnmount, on: target)
            XCTFail("An open file should prevent non-forced unmount")
        } catch {
            XCTAssertEqual(error as? SafetyError, .busyOrUnknown(target))
        }
        try handle.close()
        let remounted = try await operations.perform(.normalRemount, on: target)
        XCTAssertEqual(remounted.observation.uuid, pin)
        let readBack = try Data(contentsOf: file)
        let digest = SHA256.hash(data: payload)
        XCTAssertEqual(SHA256.hash(data: readBack), digest)
        print("Fixture F_FULLFSYNC result:", fullSync, "| SHA-256:",
              digest.map { String(format: "%02x", $0) }.joined())
        if force {
            // Only the two errors are injected. No test-side remount can satisfy this check.
            var journal = RuntimeJournal()
            journal.freshActivation = true
            journal.activationRevision = commit.revision
            try RuntimeJournalFile(directory: root).save(journal)
            try PrivateFiles.write(Data([1]), name: "fixture-refuse-eject", in: directory, replace: false)
            try PrivateFiles.write(Data(created.uuid.uuidString.utf8), name: "fixture-einval", in: directory, replace: false)
            let runtime = try StorageRuntime(directory: root, authorityProvider: { authority }, worker: executable)
            let start = Date()
            await runtime.start(requestedActive: true)
            await runtime.signal(.wake)
            for _ in 0..<90 {
                try await Task.sleep(for: .seconds(1))
                if let status = await runtime.request(.status).status,
                   status.mounts.contains(where: { $0.id == target && $0.health == .healthy }),
                   status.activity.contains(where: { $0.mount == target && $0.timestamp >= start &&
                       $0.automatic == true && $0.cause == .invalidArgument && $0.message == "operationVerified" }) {
                    break
                }
            }
            let result = await runtime.request(.status).status
            await runtime.shutdown()
            let status = try XCTUnwrap(result)
            XCTAssertEqual(status.activity.filter { $0.mount == target && $0.timestamp >= start &&
                $0.automatic == true && $0.cause == .invalidArgument && $0.message == "operationVerified" }.count, 1)
            XCTAssertEqual(status.mounts.first(where: { $0.id == target })?.health, .healthy)
            XCTAssertNil(try PrivateFiles.read("fixture-refuse-eject", from: directory))
            XCTAssertNil(try PrivateFiles.read("fixture-einval", from: directory))
            XCTAssertEqual(try DiskImages.identity(path: path, pin: created.uuid)?.mountPoint, point)
            XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: file)), digest)
            print("Local APFS forced recovery events", status.activity.prefix(8).map(\.message))
        }
        let detached = try await operations.perform(.normalUnmount, on: target)
        XCTAssertEqual(detached.observation.presence, .absent)
        XCTAssertNil(try DiskImages.attached(path))
        let readOnlySpec = MountSpec(id: target, backend: .apfsImage, mountPoint: point,
                                     expectedSource: path, expectedUUID: created.uuid, readOnly: true)
        let configRO = NativeConfiguration(mounts: [readOnlySpec], profiles: [target.rawValue: profile])
        let savedRO = try store.commit(configRO, expectedRevision: commit.revision)
        let backendRO = ProductionMountBackend(configuration: configRO, authority: authority, worker: executable,
                                                stateDirectory: root, revision: savedRO.revision)
        let operationsRO = MountOperations(coordinator: MountCoordinator(topology: try configRO.requireOperational()),
                                            backend: backendRO)
        let mountedRO = try await operationsRO.perform(.mount, on: target)
        XCTAssertNil(mountedRO.observation.writeProbe)
        let observationRO = try await backendRO.monitor(target)
        XCTAssertNil(observationRO.writeProbe)
        let inventoryRO = try await NativeInventory().capture()
        XCTAssertTrue(inventoryRO.mounts.contains { $0.mountPoint == point && $0.isReadOnly })
        XCTAssertEqual(try Data(contentsOf: file), payload)
        _ = try await operationsRO.perform(.normalUnmount, on: target)
        #else
        throw XCTSkip("Disposable production-authority integration requires a debug build")
        #endif
    }

    func testProductionWorkerRcloneNFSRoundTrip() async throws {
        #if DEBUG
        guard let source = ProcessInfo.processInfo.environment["LAZYMOUNT_PRODUCTION_RCLONE_TEST_BINARY"],
              let worker = ioWorker() else {
            throw XCTSkip("Set LAZYMOUNT_PRODUCTION_RCLONE_TEST_BINARY to test with a disposable local remote")
        }
        let root = try makeRoot()
        let suffix = String(UUID().uuidString.prefix(8))
        let rclone = root.appendingPathComponent("rclone-fixture-" + suffix)
        let point = root.appendingPathComponent("volume")
        let remote = root.appendingPathComponent("remote")
        let cache = root.appendingPathComponent("cache")
        let configPath = root.appendingPathComponent("rclone-fixture.conf")
        let rcAccount = "production-fixture-" + suffix
        let mount = MountID("fixture-rclone")
        do {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source).resolvingSymlinksInPath(), to: rclone)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        for dir in [point, remote, cache] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
        try Data("[fixture]\ntype = local\n".utf8).write(to: configPath)
        XCTAssertEqual(chmod(configPath.path, 0o600), 0)
        let remoteArg = "fixture:" + remote.path
        let backendConfig = RcloneProfile(executable: rclone.path, remote: remoteArg,
                                          configPath: configPath.path, cachePath: cache.path,
                                          arguments: ["--volname", "LazyMountFixture" + suffix,
                                                      "--vfs-cache-mode", "full", "--vfs-write-back", "1s"])
        let endpoint = RcloneEndpoint(port: try loopbackPort(), vfs: remoteArg, keychainAccount: rcAccount)
        let spec = MountSpec(id: mount, backend: .rclone, mountPoint: point.path,
                             expectedSource: "localhost:/LazyMountFixture" + suffix)
        let profile = StorageProfile(displayName: "Disposable local remote", engine: .rcloneNFS, provider: .local,
                                     rclone: backendConfig)
        let configuration = NativeConfiguration(mounts: [spec], rcloneEndpoints: [mount.rawValue: endpoint],
                                                profiles: [mount.rawValue: profile])
        let store = NativeConfigurationStore(directory: root)
        let commit = try store.commit(configuration, expectedRevision: store.load().revision)
        let authority = try ProductionAuthority(disposableDirectory: root)
        let backend = ProductionMountBackend(configuration: configuration, authority: authority, worker: worker,
                                             stateDirectory: root, revision: commit.revision)
        let coordinator = MountCoordinator(topology: try configuration.requireOperational())
        let operations = MountOperations(coordinator: coordinator, backend: backend)
        let outcome: Result<Void, Error>
        do {
            let connected = try await operations.perform(.mount, on: mount)
            XCTAssertEqual(connected.observation.presence, .mounted)
            let payload = Data(repeating: 0x4D, count: 4096)
            let file = "upload.payload"
            try payload.write(to: point.appendingPathComponent(file))
            let written = remote.appendingPathComponent(file)
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            var clean = false
            while .now < deadline {
                if (try? Data(contentsOf: written)) == payload {
                    let observed = try await backend.observe(mount)
                    if observed.dirtyWrites == .idle {
                        clean = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            guard clean else { throw ProductionBackendError.pendingWrites }
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            print("Fixture Rclone uploaded 4096 bytes; remote SHA-256:", digest)
            let disconnected = try await operations.perform(.normalUnmount, on: mount)
            XCTAssertEqual(disconnected.observation.presence, .absent)
            outcome = .success(())
        } catch { outcome = .failure(error) }

        let inventory = try await NativeInventory().capture()
        guard !inventory.mounts.contains(where: { $0.mountPoint == point.path }) else {
            try outcome.get()
            throw ProductionBackendError.operationRecoveryRequired
        }
        let state = try PrivateFiles.directory(root, create: false)
        defer { close(state) }
        guard try ManagedRclone.activeRecord(mount, state: state) == nil else {
            try outcome.get()
            throw ProductionBackendError.operationRecoveryRequired
        }
        // The item belongs to the helper's ACL. The platform Security tool
        // can remove this one known throwaway account without returning data.
        let selector = ["-s", RcloneStatus.keychainService, "-a", rcAccount]
        let security = "/usr/bin/security"
        if try ToolProcess.run(security, ["find-generic-password"] + selector).status == 0 {
            let removed = try ToolProcess.run(security, ["delete-generic-password"] + selector)
            XCTAssertEqual(removed.status, 0)
        }
        try FileManager.default.removeItem(at: root)
        try outcome.get()
        #else
        throw XCTSkip("Disposable production-authority integration requires a debug build")
        #endif
    }

    private func ioWorker() -> WorkerProcess? {
        let path = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")
        return FileManager.default.isExecutableFile(atPath: path.path) ? WorkerProcess(executable: path) : nil
    }

    private func loopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalPath.error() }
        defer { close(fd) }
        var target = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                 sin_port: 0, sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian),
                                 sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard status == 0 else { throw LocalPath.error() }
        let lookup = withUnsafeMutablePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard lookup == 0 else { throw LocalPath.error() }
        return UInt16(bigEndian: target.sin_port)
    }

    private func makeRoot() throws -> URL {
        var path = Array("/private/tmp/lazymount-production-fixture-XXXXXX".utf8CString)
        guard let result = mkdtemp(&path) else { throw LocalPath.error() }
        return URL(fileURLWithPath: String(cString: result), isDirectory: true)
    }
}
