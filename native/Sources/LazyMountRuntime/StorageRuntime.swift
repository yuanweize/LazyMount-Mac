import notify
import Foundation
import OSLog
import LazyMountCore
import LazyMountMac
import LazyMountIPC

actor StorageRuntime {
    typealias AuthorityProvider = @Sendable () throws -> ProductionAuthority
    private var retryTask: Task<Void, Never>?
    private let worker: WorkerProcess
    private var mode: RuntimeMode = .observe
    private let directory: URL
    private let configurationStore: NativeConfigurationStore
    private let journalFile: RuntimeJournalFile
    private let migrationJournal: MigrationImportJournal
    private let authorityProvider: AuthorityProvider?
    private let handoff: String?
    private var authority: ProductionAuthority?
    private let log = Logger(subsystem: "org.lazymount.native", category: "runtime")
    private let recoveryLog = Logger(subsystem: "org.lazymount.native", category: "recovery")
    private var configuration: ConfigurationSnapshot
    private var journal: RuntimeJournal
    private var coordinator: MountCoordinator
    private var monitor: StorageMonitor
    private var backend: (any MountOperationBackend)?
    private var topology: Topology
    private var active = [UUID: RuntimeOperation]()
    private var monitorTask: Task<Void, Never>?
    private var generation: UInt64 = 0 {
        didSet { notify_post(RuntimeHint.name) }
    }
    private var monitorID = UUID()
    private var recovering = Set<UUID>()
    private let inheritedOperations: Set<UUID>
    private var stopping = false
    private var quietWaiter: CheckedContinuation<Void, Never>?
    private var committing = false
    private var durable = true
    private var importingLegacy = false
    private var activating = false
    private let credentialChecksAllowed: Bool
    private var credentialCheck: UUID?
    private var credentialResults: [(UUID, SMBCredentialVerification)] = []
    private var creatingImage: UUID?
    private var imageResults: [(UUID, DiskImageCreationState)] = []

    init(directory: URL, authorityProvider: AuthorityProvider?, handoff: String? = nil, worker: WorkerProcess = WorkerProcess()) throws {
        self.worker = worker
        self.handoff = handoff
        self.directory = directory
        self.authorityProvider = authorityProvider
        configurationStore = NativeConfigurationStore(directory: directory)
        credentialChecksAllowed = directory.path == NativeConfiguration.directory.path
        journalFile = RuntimeJournalFile(directory: directory)
        migrationJournal = MigrationImportJournal(directory: directory)
        configuration = try configurationStore.load()
        let loaded = try journalFile.load()
        journal = loaded
        inheritedOperations = Set(loaded.pending.map(\.id))
        topology = try configuration.configuration.topology()
        coordinator = MountCoordinator(topology: topology, freshness: .seconds(90))
        monitor = try StorageMonitor(configuration: configuration.configuration, coordinator: coordinator)
    }

    func start(requestedActive: Bool) async {
        if credentialChecksAllowed, mode == .observe,
           let previous = try? migrationJournal.reconcile(), previous.outcome == .imported,
           previous.record.appliedAt == nil {
            do { _ = try migrationJournal.markApplied(previous.record.id) }
            catch { log.error("The imported configuration receipt could not be reconciled") }
        }
        startMonitoring()
        if authorityProvider != nil, requestedActive || (journal.freshActivation && journal.activationRevision == configuration.revision) {
            let response = await activate(expectedRevision: configuration.revision)
            if let error = response.error {
                log.notice("Runtime remained in Observe after activation check: \(error, privacy: .public)")
            }
        }
        await monitor.requestRefresh()
        log.notice("Runtime started in \(self.mode.rawValue, privacy: .public) mode")
    }

    private func startMonitoring() {
        monitorTask?.cancel()
        let id = UUID()
        monitorID = id
        let stream = monitor.updates
        monitorTask = Task { [weak self] in
            for await snapshot in stream {
                guard !Task.isCancelled else { break }
                await self?.didRefresh(snapshot, monitorID: id)
            }
        }
    }

    func signal(_ event: NativeEvent) async {
        guard !stopping else { return }
        await monitor.requestRefresh(event)
    }

    func shutdown() async {
        stopping = true
        retryTask?.cancel()
        monitorTask?.cancel()
        await monitor.stop()
        if !quiescent {
            await withCheckedContinuation { quietWaiter = $0 }
        }
        await (backend as? ProductionMountBackend)?.stopObservations()
        backend = nil
        authority = nil
        mode = .observe
        log.notice("Runtime shutdown completed after workers exited")
    }

    func request(_ request: RuntimeRequest) async -> RuntimeResponse {
        switch request {
        case .status:
            // A commit can swap coordinators while the snapshot is suspended.
            let source = coordinator
            let snapshots = await source.snapshots()
            let unresolved = Set(journal.pending.filter { active[$0.id] == nil }.map(\.mount))
            var rows = snapshots.map { unresolved.contains($0.id) ? $0.requiringRecovery() : $0 }
            for id in unresolved.sorted() where !rows.contains(where: { $0.id == id }) {
                rows.append(.pendingRecovery(id))
            }
            guard source === coordinator else { return RuntimeResponse(error: "configurationChanged") }
            return RuntimeResponse(status: RuntimeStatus(mode: mode, mounts: rows,
                activeOperations: journal.pending, automaticMounting: journal.automatic,
                activity: journal.activity, generation: generation), revision: configuration.revision)
        case .configuration:
            return RuntimeResponse(configuration: configuration.configuration, revision: configuration.revision)
        case .refresh:
            await signal(.retryProbe)
            return RuntimeResponse()
        case .activateFreshInstallation(let expectedRevision):
            guard handoff == nil else { return RuntimeResponse(error: "legacyWriterRequiresHandoff") }
            return await activate(expectedRevision: expectedRevision)
        case .operation(let id, let mutation):
            return enqueue(id, mutation, manual: true)
        case .setAutomaticMounting(let enabled):
            guard !stopping else { return RuntimeResponse(error: "runtimeStopping") }
            guard !activating else { return RuntimeResponse(error: "runtimeBusy") }
            var changed = journal
            changed.automatic = enabled
            if enabled { changed.recovery.removeAll() }
            else { retryTask?.cancel() }
            if !save(changed) { return RuntimeResponse(error: "journalWriteFailed") }
            generation &+= 1
            if enabled { await signal(.retryProbe) }
            return RuntimeResponse()
        case .commit(let next, let expectedRevision):
            return await commit(next, expectedRevision: expectedRevision)
        case .importLegacy(let expectedRevision, let installations):
            return await importLegacy(expectedRevision: expectedRevision, installations: installations)
        case .beginSMBCredentialVerification(let id, let revision, let reference):
            return beginCredentialVerification(id, revision: revision, reference: reference)
        case .smbCredentialVerification(let id):
            if credentialCheck == id { return RuntimeResponse(credentialVerification: .verifying) }
            guard let result = credentialResults.first(where: { $0.0 == id })?.1
            else { return RuntimeResponse(error: "verificationUnavailable") }
            return RuntimeResponse(credentialVerification: result)
        case .beginDiskImageCreation(let plan):
            return beginImageCreation(plan)
        case .diskImageCreation(let id):
            if creatingImage == id { return RuntimeResponse(diskImageCreation: .creating) }
            guard let result = imageResults.first(where: { $0.0 == id })?.1
            else { return RuntimeResponse(error: "imageStatusUnavailable") }
            return RuntimeResponse(diskImageCreation: result)
        }
    }

    private func activate(expectedRevision: String) async -> RuntimeResponse {
        guard !stopping, expectedRevision == configuration.revision else {
            return RuntimeResponse(error: "activationUnavailable")
        }
        if mode == .active {
            return RuntimeResponse(configuration: configuration.configuration, revision: configuration.revision)
        }
        let migrating = handoff != nil
        let restoring = (migrating ? journal.migratedActivation : journal.freshActivation)
            && journal.activationRevision == expectedRevision
        if let handoff, !restoring {
            guard !journal.migratedActivation, handoff == expectedRevision,
                  !configuration.configuration.mounts.isEmpty else {
                return RuntimeResponse(error: "configurationChanged")
            }
        }
        guard restoring || journal.pending.isEmpty else { return RuntimeResponse(error: "operationRecoveryRequired") }
        guard let authorityProvider, !stopping, !activating, !committing, !importingLegacy,
              credentialCheck == nil, durable, configuration.revision == expectedRevision
        else { return RuntimeResponse(error: "activationUnavailable") }
        activating = true
        defer { activating = false; notifyQuiescence() }
        do {
            let lease = try await Task.detached(priority: .utility) { try authorityProvider() }.value
            guard !stopping, lease.directory == directory, configuration.revision == expectedRevision else {
                return RuntimeResponse(error: "activationUnavailable")
            }
            let latest = try configurationStore.load()
            guard latest.revision == expectedRevision else { return RuntimeResponse(error: "configurationChanged") }
            if let receipt = try migrationJournal.reconcile(),
               !migrating || (!restoring && receipt.outcome != .imported) {
                return RuntimeResponse(error: "legacyWriterRequiresHandoff")
            }
            if !migrating, !restoring, !latest.configuration.mounts.isEmpty {
                let live = try await NativeInventory().capture()
                guard !stopping, !latest.configuration.mounts.contains(where: { spec in
                    live.mounts.contains(where: { $0.mountPoint == spec.mountPoint })
                }) else { return RuntimeResponse(error: "legacyWriterRequiresHandoff") }
            }
            let activationConfig: ConfigurationSnapshot
            if latest.revision == NativeConfigurationStore.emptyRevision {
                activationConfig = try configurationStore.commit(NativeConfiguration(mounts: [], profiles: [:]),
                                                                   expectedRevision: expectedRevision)
            } else {
                activationConfig = latest
            }
            let validated = try activationConfig.configuration.requireOperational()
            let activeCoordinator = MountCoordinator(topology: validated, freshness: .seconds(90))
            let activeBackend = ProductionMountBackend(configuration: activationConfig.configuration, authority: lease, worker: worker,
                                                       stateDirectory: directory, revision: activationConfig.revision)
            let activeMonitor = try StorageMonitor(configuration: activationConfig.configuration,
                                                   coordinator: activeCoordinator, backend: activeBackend)
            if migrating, !restoring {
                try await Task.detached(priority: .utility) {
                    try FreshInstallationAuthority.verifyRetiredProviders(activationConfig.configuration)
                }.value
                // Adopt only independently identified, readable kernel mounts.
                // Legacy userspace mounts must be drained and removed first.
                for id in validated.mountOrder {
                    let observation = try await activeBackend.observe(id)
                    guard let spec = validated.mounts[id],
                          Self.admissibleForHandoff(spec, observation),
                          !stopping else { return RuntimeResponse(error: "legacyWriterRequiresHandoff") }
                }
                guard try configurationStore.load().revision == expectedRevision else {
                    return RuntimeResponse(error: "configurationChanged")
                }
            }
            var change = journal
            if !restoring { change.automatic = migrating ? false : change.automatic }
            for id in validated.mountOrder where !change.pending.contains(where: { $0.mount == id }) {
                if let (operation, mutation) = try activeBackend.interrupted(id) {
                    change.pending.append(RuntimeOperation(id: operation, mount: id, mutation: mutation))
                }
            }
            change.activationRevision = activationConfig.revision
            change.freshActivation = !migrating
            change.migratedActivation = migrating
            guard save(change) else { return RuntimeResponse(error: "journalWriteFailed") }
            let oldMonitor = monitor
            configuration = activationConfig
            topology = validated
            authority = lease
            coordinator = activeCoordinator
            backend = activeBackend
            monitor = activeMonitor
            mode = .active
            generation &+= 1
            startMonitoring()
            await oldMonitor.stop()
            await signal(.manual)
            return RuntimeResponse(configuration: configuration.configuration, revision: configuration.revision)
        } catch ProductionBackendError.writerBusy {
            return RuntimeResponse(error: "legacyWriterRequiresHandoff")
        } catch {
            return RuntimeResponse(error: "activationUnavailable")
        }
    }

    static func admissibleForHandoff(_ spec: MountSpec, _ observation: Observation) -> Bool {
        guard observation.failure == .none, observation.dirtyWrites == .idle else { return false }
        if observation.presence == .absent { return observation.handles == .idle }
        guard spec.backend != .rclone, observation.filesystemID != nil, observation.probe == .passed else { return false }
        return MountCoordinator.identityMatches(spec, observation)
    }

    private func importLegacy(expectedRevision: String, installations: [LegacyInstallation]) async -> RuntimeResponse {
        guard mode == .observe, credentialChecksAllowed, !stopping, !committing, !activating, credentialCheck == nil,
              !importingLegacy, durable, configuration.revision == expectedRevision
        else { return RuntimeResponse(error: "migrationUnavailable") }
        importingLegacy = true
        defer { importingLegacy = false; notifyQuiescence() }
        let current = configuration.configuration
        do {
            let plan = try await Task.detached(priority: .utility) {
                try LegacyMigration.discover(current: current)
            }.value
            guard !stopping, !committing, credentialCheck == nil, configuration.revision == expectedRevision,
                  plan.canImport, plan.installations == installations
            else { return RuntimeResponse(error: "migrationReviewChanged") }
            let prepared = try configurationStore.prepare(plan.configuration)
            let record = try migrationJournal.prepare(proposed: prepared, expectedRevision: expectedRevision,
                                                       installations: plan.installations)
            return await commit(plan.configuration, expectedRevision: expectedRevision, prepared: prepared,
                                migrationOperation: record.id)
        } catch {
            return RuntimeResponse(error: "migrationJournalUnavailable")
        }
    }

    private func beginImageCreation(_ plan: DiskImageCreationPlan) -> RuntimeResponse {
        guard mode == .active, let backend = backend as? ProductionMountBackend else {
            return RuntimeResponse(error: "observeOnly")
        }
        guard !stopping, !committing, durable, creatingImage == nil, active.isEmpty,
              recovering.isEmpty, journal.pending.isEmpty else { return RuntimeResponse(error: "runtimeBusy") }
        let id = UUID()
        creatingImage = id
        Task {
            let result: DiskImageCreationState
            do { result = .completed(try await backend.createDiskImage(plan)) }
            catch { result = .failed(Self.operationMessage(error)) }
            imageResults.insert((id, result), at: 0)
            if imageResults.count > 8 { imageResults.removeLast() }
            creatingImage = nil
            notifyQuiescence()
            await signal(.manual)
        }
        return RuntimeResponse(operationID: id)
    }

    private func beginCredentialVerification(_ id: MountID, revision: String,
                                             reference: CredentialReference) -> RuntimeResponse {
        guard mode == .observe, credentialChecksAllowed, !stopping, !committing, !activating, durable, credentialCheck == nil,
              configuration.revision == revision,
              let spec = topology.mounts[id], spec.backend == .smb,
              let profile = configuration.configuration.profile(for: id)?.withSMBCredential(reference),
              let candidate = try? configuration.configuration.replacing(mount: spec, profile: profile)
        else { return RuntimeResponse(error: "credentialCheckUnavailable") }
        let operation = UUID()
        credentialCheck = operation
        Task {
            let failure = await CredentialAvailability.verifyCandidate(id: id, revision: revision, reference: reference)
            if let failure {
                credentialResults.insert((operation, .failed(failure.rawValue)), at: 0)
            } else {
                let result = await commit(candidate, expectedRevision: revision, credentialOperation: operation)
                credentialResults.insert((operation, result.error.map { .failed($0) } ?? .saved), at: 0)
            }
            credentialCheck = nil
            if credentialResults.count > 8 { credentialResults.removeLast() }
            notifyQuiescence()
        }
        return RuntimeResponse(operationID: operation)
    }

    private func didRefresh(_ snapshot: EngineSnapshot, monitorID: UUID) {
        guard self.monitorID == monitorID, !stopping else { return }
        generation &+= 1
        guard mode == .active, durable, !committing, creatingImage == nil else { return }
        guard !snapshot.refreshing else { return }
        attemptReconciliation()
        guard journal.automatic else { return }
        let rows = Dictionary(uniqueKeysWithValues: snapshot.configuredMounts.map { ($0.id, $0) })
        var changed = journal
        for (id, row) in rows where row.health == .healthy {
            changed.recovery.removeValue(forKey: id.rawValue)
        }
        if changed.recovery.count != journal.recovery.count {
            guard save(changed) else { return }
        }
        scheduleRetry()
        for id in topology.mountOrder where active.count + recovering.count < 2 {
            guard let state = rows[id], let spec = topology.mounts[id],
                  let profile = configuration.configuration.profile(for: id), profile.enabled, profile.autoMount,
                  !journal.suppressed.contains(id), journal.recovery[id.rawValue]?.permitsAttempt(at: Date()) != false,
                  topology.ancestors(of: id).allSatisfy({ rows[$0]?.health == .healthy }),
                  topology.descendants(of: id).allSatisfy({ child in
                      guard let row = rows[child], let image = topology.mounts[child] else { return false }
                      return row.health == .offline || (state.observation.presence == .absent &&
                          row.observation.permitsBackingMount(spec, image: image))
                  })
            else { continue }
            let observation = state.observation
            if (state.health == .offline && observation.presence == .absent && observation.failure == .none)
                || observation.resumableAttachment(spec) {
                _ = enqueue(id, .mount, manual: false)
            } else if observation.recoverableImage(spec) {
                _ = enqueue(id, .normalRemount, manual: false, cause: observation.failure)
            }
        }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        let now = Date()
        guard let next = journal.recovery.values.compactMap({ $0.nextRetry }).filter({ $0 > now }).min() else { return }
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(min(300, next.timeIntervalSince(now)))) } catch { return }
            await self?.signal(.retryProbe)
        }
    }

    private func enqueue(_ id: MountID, _ mutation: Mutation, manual: Bool, cause: FailureKind? = nil) -> RuntimeResponse {
        guard mode == .active, let backend else { return RuntimeResponse(error: "observeOnly") }
        guard !stopping, !committing, durable, creatingImage == nil else { return RuntimeResponse(error: "runtimeUnavailable") }
        let profile = configuration.configuration.profile(for: id)
        guard profile != nil, profile?.enabled == true || mutation == .normalUnmount else {
            return RuntimeResponse(error: "storageDisabledOrUnknown")
        }
        guard active.count + recovering.count < 2 else { return RuntimeResponse(error: "runtimeBusy") }
        let scope = topology.operationScope(for: id)
        if let conflict = journal.pending.first(where: { !scope.isDisjoint(with: topology.operationScope(for: $0.mount)) }) {
            return RuntimeResponse(error: active[conflict.id] == nil ?
                                   "unresolvedPriorOperation" : "relatedOperationInProgress")
        }
        let operation = RuntimeOperation(mount: id, mutation: mutation, manual: manual)
        var changed = journal
        changed.pending.append(operation)
        if manual { changed.recovery.removeValue(forKey: id.rawValue) }
        append(RuntimeActivity(id: operation.id, mount: id, message: "operationAccepted"), to: &changed)
        guard save(changed) else { return RuntimeResponse(error: "journalWriteFailed") }
        active[operation.id] = operation
        generation &+= 1
        let operations = MountOperations(coordinator: coordinator, backend: backend)
        let logger = recoveryLog
        Task {
            let time = ContinuousClock.now
            let message: String
            do {
                _ = try await operations.perform(mutation, on: id, operationID: operation.id)
                message = "operationVerified"
            } catch {
                message = Self.operationMessage(error)
            }
            logger.notice("Operation \(operation.id.uuidString, privacy: .public) mount \(id.rawValue, privacy: .private) result \(message, privacy: .public) elapsed \(String(describing: time.duration(to: .now)), privacy: .public)")
            await finish(operation, message: message, manual: manual, cause: cause)
        }
        return RuntimeResponse(operationID: operation.id)
    }

    private func finish(_ operation: RuntimeOperation, message: String, manual: Bool, cause: FailureKind?) async {
        active.removeValue(forKey: operation.id)
        var changed = journal
        if !["workerExitUnconfirmed", "observationsChanged", "verificationUnconfirmed",
             "operationRecoveryRequired", "workerTimedOut"].contains(message) {
            changed.pending.removeAll { $0.id == operation.id }
        }
        if message == "operationVerified" {
            changed.recovery.removeValue(forKey: operation.mount.rawValue)
            if manual {
                if operation.mutation == .normalUnmount { changed.suppressed.insert(operation.mount) }
                else { changed.suppressed.remove(operation.mount) }
            }
        } else if operation.mutation != .normalUnmount {
            var schedule = changed.recovery[operation.mount.rawValue] ?? RecoverySchedule()
            if ["identityChanged", "permissionDenied", "authenticationUnavailable", "offlineCheckFailed",
                "repairFailed", "releaseFailed", "capacityExceeded", "unsafeTarget"].contains(message) {
                schedule.recordFailure(.unknown, now: Date(), cooldown: 300, jitter: 0)
            } else {
                schedule.recordRecoveryFailure(now: Date(), transient: [
                    "busy", "writesOrHandlesUnverified", "transportUnavailable", "backingStorageUnavailable",
                    "relatedOperationInProgress", "evidenceExpired", "dependencyChanged"
                ].contains(message))
            }
            changed.recovery[operation.mount.rawValue] = schedule
        }
        append(RuntimeActivity(mount: operation.mount, message: message, automatic: !manual, cause: cause), to: &changed)
        _ = save(changed)
        generation &+= 1
        if stopping {
            notifyQuiescence()
        } else {
            await signal(message == "operationVerified" ? .retryProbe : .manual)
        }
    }

    private func attemptReconciliation() {
        guard let backend = backend as? ProductionMountBackend else { return }
        let available = 2 - active.count - recovering.count
        guard available > 0 else { return }
        let pending = journal.pending.filter { active[$0.id] == nil && !recovering.contains($0.id) }
        for operation in pending.prefix(available) {
            reconcile(operation, with: backend)
        }
    }

    private func reconcile(_ operation: RuntimeOperation, with backend: ProductionMountBackend) {
        recovering.insert(operation.id)
        Task {
            let result = await backend.reconcile(operation.mount, mutation: operation.mutation, operationID: operation.id)
            if result != .unresolved {
                await coordinator.releaseReconciled(operationID: operation.id, mount: operation.mount)
                var changed = journal
                changed.pending.removeAll { $0.id == operation.id }
                // A prior attach explicitly supersedes an earlier manual disconnect.
                // Never infer that intention from a healthy external mount alone.
                let resume = operation.manual != false && operation.mutation != .normalUnmount
                if resume { changed.suppressed.remove(operation.mount) }
                // An old intent cannot keep a restart blocked after scoped reconciliation.
                // Within this process a settled attachment is not proof of a working write.
                if inheritedOperations.contains(operation.id) || resume {
                    changed.recovery.removeValue(forKey: operation.mount.rawValue)
                }
                if result == .confirmed && operation.manual == true {
                    if operation.mutation == .normalUnmount { changed.suppressed.insert(operation.mount) }
                    else { changed.suppressed.remove(operation.mount) }
                }
                append(RuntimeActivity(mount: operation.mount, message: "journalReconciled"), to: &changed)
                _ = save(changed)
                generation &+= 1
            }
            recovering.remove(operation.id)
            notifyQuiescence()
            if result != .unresolved { await signal(.retryProbe) }
        }
    }

    private var quiescent: Bool {
        !activating && !committing && !importingLegacy && active.isEmpty && recovering.isEmpty
            && credentialCheck == nil && creatingImage == nil
    }

    private func notifyQuiescence() {
        if stopping && quiescent {
            quietWaiter?.resume()
            quietWaiter = nil
        }
    }

    private func save(_ next: RuntimeJournal) -> Bool {
        do {
            try journalFile.save(next)
            journal = next
            return true
        } catch {
            durable = false
            log.fault("Runtime journal write failed. Storage mutations are disabled")
            return false
        }
    }

    private func append(_ item: RuntimeActivity, to journal: inout RuntimeJournal) {
        journal.activity.insert(item, at: 0)
        if journal.activity.count > 128 { journal.activity.removeLast(journal.activity.count - 128) }
    }

    private func commit(_ candidate: NativeConfiguration, expectedRevision: String,
                        credentialOperation: UUID? = nil,
                        prepared alreadyPrepared: NativeConfigurationStore.Prepared? = nil,
                        migrationOperation: UUID? = nil) async -> RuntimeResponse {
        guard !stopping, !committing, !activating, active.isEmpty, recovering.isEmpty, journal.pending.isEmpty,
              credentialCheck == credentialOperation, creatingImage == nil, durable else {
            return RuntimeResponse(error: "runtimeBusy")
        }
        committing = true
        defer { committing = false; notifyQuiescence() }
        do {
            let topology = try candidate.topology()
            if mode == .active {
                try candidate.requireOperational()
                let live = try await NativeInventory().capture()
                for old in configuration.configuration.mounts where
                    live.mounts.contains(where: { $0.mountPoint == old.mountPoint }) {
                    var comparable = old
                    comparable.recovery = topology.mounts[old.id]?.recovery
                    guard topology.mounts[old.id] == comparable,
                          configuration.configuration.profile(for: old.id)?.engine == candidate.profile(for: old.id)?.engine,
                          configuration.configuration.profile(for: old.id)?.smb == candidate.profile(for: old.id)?.smb,
                          configuration.configuration.profile(for: old.id)?.rclone == candidate.profile(for: old.id)?.rclone
                    else { return RuntimeResponse(error: "disconnectStorageBeforeChangingIdentity") }
                }
            }
            let nextCoordinator = MountCoordinator(topology: topology, freshness: .seconds(90))
            let prepared = try alreadyPrepared ?? configurationStore.prepare(candidate)
            let previousBackend = backend
            let nextBackend = authority.map {
                ProductionMountBackend(configuration: prepared.snapshot.configuration, authority: $0, worker: worker,
                                       stateDirectory: directory, revision: prepared.snapshot.revision)
            }
            let nextMonitor = try StorageMonitor(configuration: candidate, coordinator: nextCoordinator, backend: nextBackend)
            guard !stopping else { return RuntimeResponse(error: "runtimeStopping") }
            let saved = try ProductionMountBackend.withImageCreationIdle(in: directory) {
                try configurationStore.commit(prepared, expectedRevision: expectedRevision)
            }
            if mode == .active {
                var change = journal
                for spec in candidate.mounts where self.topology.mounts[spec.id] != spec {
                    change.recovery.removeValue(forKey: spec.id.rawValue)
                }
                change.activationRevision = saved.revision
                _ = save(change)
            }
            var receiptPending = false
            if let migrationOperation {
                do { _ = try migrationJournal.markApplied(migrationOperation) }
                catch {
                    receiptPending = true
                    log.error("The configuration import committed but its receipt needs reconciliation")
                }
            }
            let previousMonitor = monitor
            configuration = saved
            self.topology = topology
            coordinator = nextCoordinator
            monitor = nextMonitor
            backend = nextBackend
            startMonitoring()
            await previousMonitor.stop()
            await (previousBackend as? ProductionMountBackend)?.stopObservations()
            await monitor.requestRefresh(.manual)
            return RuntimeResponse(configuration: saved.configuration, revision: saved.revision,
                                   migrationReceiptPending: receiptPending ? true : nil)
        } catch {
            return RuntimeResponse(error: "configurationRejectedOrChanged")
        }
    }

    private static func operationMessage(_ error: Error) -> String {
        if let error = error as? ProductionBackendError { return error.rawValue }
        guard let safety = error as? SafetyError else { return "backendFailed" }
        switch safety {
        case .workerExitUnconfirmed: return "workerExitUnconfirmed"
        case .verificationUnconfirmed: return "verificationUnconfirmed"
        case .observationChanged: return "observationsChanged"
        case .operationTimedOut: return "workerTimedOut"
        case .dependentNotAbsent: return "dependentStorageInUse"
        case .dependencyNotHealthy: return "backingStorageUnavailable"
        case .busyOrUnknown: return "writesOrHandlesUnverified"
        case .unverifiedIdentity: return "identityUnverified"
        case .unsafePresence: return "mountPointUnsafe"
        case .operationInProgress: return "relatedOperationInProgress"
        case .staleObservation: return "evidenceExpired"
        case .unsafeFailure: return "recoveryUnsafe"
        default: return "operationRejected"
        }
    }
}
