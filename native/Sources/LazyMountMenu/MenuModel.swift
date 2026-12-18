import notify
import AppKit
import LazyMountCore
import LazyMountIPC
import LazyMountMac
import SwiftUI
import UniformTypeIdentifiers

enum ServiceAvailability: Equatable {
    case connecting, unavailable, observing, active

    var title: LocalizedStringKey {
        switch self {
        case .connecting: "Checking service"
        case .unavailable: "Service unavailable"
        case .observing: "Observing storage"
        case .active: "Service running"
        }
    }

    var symbol: String {
        switch self {
        case .connecting: "circle.dotted"
        case .unavailable: "exclamationmark.circle"
        case .observing: "eye"
        case .active: "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .connecting: .secondary
        case .unavailable: .orange
        case .observing: .blue
        case .active: .green
        }
    }
}

struct VolumeRow: Identifiable, Equatable {
    let spec: MountSpec
    let name: String
    let enabled: Bool
    let engine: String
    let snapshot: MountSnapshot?
    let operationID: UUID?
    let mutation: Mutation?
    var recovery: RecoveryDetails?

    var waitingForCredential: Bool {
        guard enabled, !stale, health == .offline, mutation == nil, recovery?.state?.suppressed != true,
              let error = recovery?.unresolvedError else { return false }
        return ["authenticationUnavailable", "keychainAuthorizationRequired"].contains(error)
    }

    var id: MountID { spec.id }
    var protocolName: LocalizedStringKey {
        switch spec.backend {
        case .smb: "SMB"
        case .apfsImage: "APFS"
        case .rclone: "Rclone"
        }
    }

    var stale: Bool {
        guard let time = snapshot?.observedAt else { return true }
        return !(0..<90).contains(Date().timeIntervalSince(time))
    }
    var health: Health {
        if snapshot?.observation.failure == .recoveryRequired { return .blocked }
        guard !stale, let snapshot else { return .unknown }
        if spec.backend == .apfsImage && snapshot.health == .healthy {
            if snapshot.observation.failure != .none || snapshot.observation.writeProbe == .failed { return .blocked }
            if spec.readOnly != true && snapshot.observation.writeProbe != .passed { return .degraded }
        }
        return snapshot.health
    }
    /// Mutations the runtime safety gate would currently accept, evaluated by
    /// `MountCoordinator.checkSafety` over the same published snapshots.
    var permitted: Set<Mutation> = []
    func permits(_ requested: Mutation) -> Bool { enabled && !stale && mutation == nil && permitted.contains(requested) }

    private var readableWithUnknownQueue: Bool {
        health == .healthy && spec.backend == .rclone && snapshot?.observation.transfers == nil
    }

    var status: LocalizedStringKey {
        if snapshot?.observation.failure == .recoveryRequired { return "Recovery required" }
        if health == .blocked && mutation != nil { return "Blocked" }
        if let mutation {
            switch mutation {
            case .mount: return "Connecting"
            case .normalUnmount: return "Disconnecting"
            case .normalRemount: return "Reconnecting"
            }
        }
        if stale { return snapshot == nil ? "Not verified" : "Check expired" }
        if let o = snapshot?.observation {
            if spec.backend == .apfsImage && (o.writeProbe == .failed || health == .blocked) {
                return "Recovery required"
            }
            switch o.failure {
            case .permission: return "Access denied"
            case .identityMismatch: return "Identity mismatch"
            case .timeout: return "Check timed out"
            case .busy: return "Volume busy"
            case .transport: return "Connection failed"
            case .corruption: return "Integrity error"
            default: break
            }
            if o.presence == .mounted && !identityVerified { return "Identity mismatch" }
            if o.presence == .occupied || o.presence == .unreadable { return "Mount point blocked" }
            if let queue = o.transfers {
                if queue.cacheFull { return "Cache full" }
                if queue.errors > 0 { return "Upload errors" }
            }
            if o.probe == .failed { return "Read failed" }
        }
        if !enabled && health == .offline { return "Disabled" }
        if health == .offline {
            if recovery?.state?.suppressed == true { return "Paused" }
            if waitingForCredential { return "Waiting for credentials" }
            if recovery?.state?.requiresAction == true { return "Action required" }
            if recovery?.unresolvedError == "transportUnavailable" { return "Waiting for network" }
        }
        if readableWithUnknownQueue {
            return "Readable · Queue unknown"
        }
        switch health {
        case .healthy:
            if spec.backend == .apfsImage && spec.readOnly != true { return "Writable · Write-back unknown" }
            return "Read verified"
        case .degraded: return presence == .mounted ? "Mounted · Check needed" : "Check needed"
        case .offline: return "Offline"
        case .unknown: return "Not verified"
        case .blocked: return "Blocked"
        case .recovering: return "Checking"
        }
    }

    var tint: Color {
        if health == .blocked { return .red }
        if mutation != nil { return .blue }
        if !enabled { return .secondary }
        if waitingForCredential || readableWithUnknownQueue { return .orange }
        switch health {
        case .healthy: return .green
        case .degraded: return .orange
        case .blocked: return .red
        case .offline, .unknown: return .secondary
        case .recovering: return .blue
        }
    }

    var symbol: String {
        if health == .blocked { return "exclamationmark.octagon.fill" }
        if mutation != nil { return "arrow.trianglehead.clockwise.rotate.90" }
        if !enabled { return "pause.circle" }
        if waitingForCredential { return "lock.fill" }
        if readableWithUnknownQueue { return "questionmark.circle.fill" }
        switch health {
        case .healthy: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.circle"
        case .blocked: return "exclamationmark.octagon.fill"
        case .offline: return "minus.circle"
        case .unknown: return "questionmark.circle"
        case .recovering: return "arrow.clockwise.circle"
        }
    }

    var presence: Presence { snapshot?.observation.presence ?? .unknown }
    var identityVerified: Bool {
        guard let o = snapshot?.observation, o.filesystemID != nil, o.failure != .identityMismatch else { return false }
        return MountCoordinator.identityMatches(spec, o)
    }

    var finderURL: URL? {
        guard identityVerified, health == .healthy, snapshot?.observation.probe == .passed else { return nil }
        return URL(fileURLWithPath: spec.mountPoint, isDirectory: true)
    }
}

struct QuickVolume: Identifiable, Equatable {
    let id: MountID
    let name: String
    let engine: String
    let backend: Backend
    let mounted: Bool
    let enabled: Bool
    let health: Health
    let mutation: Mutation?
    let canOpen: Bool
    let parents: Set<MountID>
    let usedPercent: Int?

    init(_ row: VolumeRow) {
        status = row.status
        permitted = row.mutation == nil ? row.permitted : []
        absent = row.presence == .absent
        id = row.id
        name = row.name
        engine = row.engine
        backend = row.spec.backend
        mounted = row.presence == .mounted
        enabled = row.enabled
        health = row.health
        mutation = row.mutation
        canOpen = row.finderURL != nil
        parents = row.spec.dependencies
        if mounted, let cap = row.snapshot?.observation.capacity, cap.totalBytes > 0,
           cap.availableBytes <= cap.totalBytes {
            usedPercent = Int((100 * (1 - Double(cap.availableBytes) / Double(cap.totalBytes))).rounded())
        } else {
            usedPercent = nil
        }
    }

    let status: LocalizedStringKey
    let permitted: Set<Mutation>
    let absent: Bool
    func permits(_ requested: Mutation) -> Bool { permitted.contains(requested) }
    var warning: Bool { [.blocked, .degraded].contains(health) }
}

struct QuickState: Equatable {
    var service: ServiceAvailability = .connecting
    var rows = [QuickVolume]()
    var automatic: Bool?
}

@MainActor
final class QuickModel: ObservableObject {
    @Published private(set) var state = QuickState()
    func update(_ next: QuickState) {
        if next != state { state = next }
    }
}

struct ManagerActivity: Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let mount: MountID?
    let message: String
    let automatic: Bool?
    let cause: FailureKind?
}

@MainActor
final class MenuModel: ObservableObject {
    @Published private(set) var rows = [VolumeRow]()
    @Published private(set) var activity = [ManagerActivity]()
    @Published private(set) var service: ServiceAvailability = .connecting
    @Published private(set) var automatic: Bool?
    @Published private(set) var operationNotice: String?
    @Published private(set) var revision: String?
    @Published var page: ManagerPage = .overview
    @Published var presentsSetup = false

    private(set) var configuration: NativeConfiguration?
    let quick = QuickModel()
    private let client = RuntimeClient()
    private var polling: Task<Void, Never>?
    private var querying = false
    private var hintToken: Int32 = -1
    private var hintedRefresh: Task<Void, Never>?
    private var refreshAgain = false
    private var visiblePanels = Set<String>()
    private var fallbackTasks = [Task<Void, Never>]()
    private var fallbackEvents: NativeEvents?
    private var fallbackEngine: ShadowEngine?
    private var fallbackReport: EngineReport?
    #if DEBUG
    private var fixtureChecks = 0
    #endif

    init() {
        #if DEBUG
        if CommandLine.arguments.contains("--interface-fixture") {
            Task { await configureInterfaceFixture() }
            return
        }
        #endif
        let result = notify_register_dispatch(RuntimeHint.name, &hintToken, .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleStatus() }
        }
        if result != NOTIFY_STATUS_OK { hintToken = -1 }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshStatus()
                guard let delay = self?.pollDelay else { return }
                do { try await Task.sleep(for: delay, tolerance: .milliseconds(500)) }
                catch { return }
            }
        }
    }

    private var pollDelay: Duration {
        let fallback = hintToken < 0 || service == .unavailable
        return .seconds(visiblePanels.isEmpty ? (fallback ? 15 : 60) : (fallback ? 3 : 15))
    }

    private func scheduleStatus() {
        guard hintedRefresh == nil, !visiblePanels.isEmpty else { return }
        hintedRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            self?.hintedRefresh = nil
            await self?.refreshStatus()
        }
    }

    func visibility(_ panel: String, _ visible: Bool) {
        if visible {
            guard visiblePanels.insert(panel).inserted else { return }
            #if DEBUG
            if CommandLine.arguments.contains("--interface-fixture") { return }
            #endif
            Task { await refreshStatus() }
        } else {
            visiblePanels.remove(panel)
            if visiblePanels.isEmpty {
                hintedRefresh?.cancel()
                hintedRefresh = nil
            }
        }
    }

    func refresh() {
        Task {
            #if DEBUG
            if CommandLine.arguments.contains("--interface-fixture") {
                await configureInterfaceFixture()
                return
            }
            #endif
            if service == .unavailable {
                await refreshStatus()
                await fallbackEngine?.requestRefresh()
            } else {
                await send(.refresh)
            }
        }
    }

    func operate(_ id: MountID, _ mutation: Mutation) {
        guard service == .active,
              Self.withPermissions(rows).first(where: { $0.id == id })?.permits(mutation) == true else { return }
        Task { await send(.operation(id, mutation)) }
    }

    func setAutomatic(_ enabled: Bool) {
        guard service == .active else { return }
        Task { await send(.setAutomaticMounting(enabled)) }
    }

    func authorize(_ binding: MountSpec, force: Bool, repair: Bool) {
        guard let revision, let config = configuration, service == .active,
              let index = config.mounts.firstIndex(of: binding),
              let permission = MountSpec.ImageRecovery(binding: binding, forceDetach: force, repair: repair)
        else { return }
        if (force && binding.authorizedRecovery?.forceDetach != true) ||
            (repair && binding.authorizedRecovery?.repair != true) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Allow automatic recovery for this image?")
            alert.informativeText = permission.source + "\n" + permission.volume.uuidString + "\n\n" +
                String(localized: "Forced detach can lose unsaved changes. First Aid can modify the file system.")
            alert.addButton(withTitle: String(localized: "Allow"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        var mounts = config.mounts
        mounts[index].recovery = force || repair ? permission : nil
        let updated = NativeConfiguration(mounts: mounts, rcloneEndpoints: config.rcloneEndpoints, profiles: config.profiles)
        Task {
            do { try await commit(updated, expectedRevision: revision) }
            catch { operationNotice = error.localizedDescription }
        }
    }

    func dismissNotice() { operationNotice = nil }

    func openInFinder(_ id: MountID) {
        guard let url = rows.first(where: { $0.id == id })?.finderURL else { return }
        NSWorkspace.shared.open(url)
    }

    func configurationSnapshot() async throws -> (NativeConfiguration, String) {
        let response = try await client.request(.configuration)
        guard response.error == nil, let config = response.configuration, let revision = response.revision else {
            throw EditorError.serviceUnavailable
        }
        return (config, revision)
    }

    func commit(_ updated: NativeConfiguration, expectedRevision: String) async throws {
        let response = try await client.request(.commit(updated, expectedRevision: expectedRevision))
        if let error = response.error { throw EditorError.runtime(error) }
        configuration = response.configuration ?? updated
        revision = response.revision
        await refreshStatus()
    }

    func activateFreshInstallation(expectedRevision: String) async throws {
        let response = try await client.request(.activateFreshInstallation(expectedRevision: expectedRevision))
        if let error = response.error { throw EditorError.runtime(error) }
        guard let updated = response.configuration else { throw EditorError.serviceUnavailable }
        configuration = updated
        revision = response.revision
        await refreshStatus()
    }

    func importLegacy(_ plan: LegacyMigrationPlan, expectedRevision: String) async throws -> Bool {
        let response = try await client.request(.importLegacy(expectedRevision: expectedRevision,
                                                              installations: plan.installations))
        if let error = response.error { throw EditorError.runtime(error) }
        guard let imported = response.configuration else { throw EditorError.serviceUnavailable }
        configuration = imported
        revision = response.revision
        await refreshStatus()
        return response.migrationReceiptPending != true
    }

    func beginSMBCredentialVerification(_ id: MountID, revision: String, reference: CredentialReference) async throws -> UUID? {
        let response = try await client.request(.beginSMBCredentialVerification(id, revision: revision, reference: reference))
        return response.operationID
    }

    func awaitSMBCredentialVerification(_ id: UUID) async throws -> SMBCredentialVerification {
        let deadline = ContinuousClock.now.advanced(by: .seconds(52))
        var delay = 200
        while .now < deadline {
            let response = try await client.request(.smbCredentialVerification(id))
            guard let result = response.credentialVerification else { throw EditorError.serviceUnavailable }
            switch result {
            case .verifying:
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(1500, delay * 2)
            case .saved:
                let snapshot = try await configurationSnapshot()
                configuration = snapshot.0
                revision = snapshot.1
                await refreshStatus()
                return result
            case .failed: return result
            }
        }
        return .verifying
    }

    func createDiskImage(_ plan: DiskImageCreationPlan) async throws -> DiskImageCreationState {
        let accepted = try await client.request(.beginDiskImageCreation(plan))
        guard let id = accepted.operationID else { return .failed(accepted.error ?? "runtimeUnavailable") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(65))
        var delay = 200
        while .now < deadline {
            let response = try await client.request(.diskImageCreation(id))
            guard let result = response.diskImageCreation else { throw EditorError.serviceUnavailable }
            switch result {
            case .creating:
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(1500, delay * 2)
            case .completed, .failed: return result
            }
        }
        return .creating
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "LazyMount-Diagnostics.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        struct MountReport: Encodable {
            let backend: String
            let health: String
            let presence: String
            let failure: String?
            let observed: Date?
        }
        struct Report: Encodable {
            let generated: Date
            let mode: String
            let observations: [MountReport]
            let legacyInventory: [String: Int]?
        }
        let report = Report(generated: Date(), mode: String(describing: service), observations: rows.map {
            MountReport(backend: $0.spec.backend.rawValue, health: $0.health.rawValue,
                        presence: $0.presence.rawValue, failure: $0.snapshot?.observation.failure.rawValue,
                        observed: $0.snapshot?.observedAt)
        }, legacyInventory: fallbackReport?.inventoryCounts)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(report).write(to: url, options: .atomic)
        } catch { operationNotice = "Could not save diagnostics." }
    }

    func exportConfiguration() {
        guard let configuration else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "LazyMount-Configuration.json"
        panel.message = "This file contains connection addresses and account references."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(configuration).write(to: url, options: .atomic)
        } catch { operationNotice = "Could not export the configuration." }
    }

    func importConfiguration() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let info = try url.resourceValues(forKeys: [.fileSizeKey])
                guard info.fileSize ?? 0 <= 262_144 else { throw EditorError.invalidImport }
                let decoded = try JSONDecoder().decode(NativeConfiguration.self, from: Data(contentsOf: url))
                _ = try decoded.topology()
                var bindings = decoded.mounts
                for index in bindings.indices { bindings[index].recovery = nil }
                let candidate = NativeConfiguration(mounts: bindings, rcloneEndpoints: decoded.rcloneEndpoints,
                                                    profiles: decoded.profiles)
                _ = try candidate.topology()
                let (_, currentRevision) = try await configurationSnapshot()
                let alert = NSAlert()
                alert.messageText = "Replace the saved configuration?"
                alert.informativeText = "The service checks the imported configuration against currently mounted storage."
                alert.addButton(withTitle: "Replace")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn {
                    try await commit(candidate, expectedRevision: currentRevision)
                }
            } catch {
                operationNotice = EditorError.display(error)
            }
        }
    }

    func stop() {
        polling?.cancel()
        polling = nil
        hintedRefresh?.cancel()
        if hintToken >= 0 { notify_cancel(hintToken); hintToken = -1 }
        stopFallback()
    }

    private func send(_ request: RuntimeRequest) async {
        do {
            let response = try await client.request(request)
            operationNotice = response.error
            if let status = response.status { apply(status) }
        } catch { operationNotice = "The storage service could not be reached." }
        await refreshStatus()
    }

    private func refreshStatus() async {
        guard !querying else { refreshAgain = true; return }
        querying = true
        defer {
            querying = false
            if refreshAgain { refreshAgain = false; scheduleStatus() }
        }
        do {
            let response = try await client.request(.status)
            guard response.error == nil, let status = response.status else {
                throw EditorError.serviceUnavailable
            }
            guard !Task.isCancelled else { return }
            if configuration == nil || service == .unavailable ||
                response.revision.map({ $0 != revision }) == true {
                let result = try await configurationSnapshot()
                guard !Task.isCancelled else { return }
                if let observed = response.revision, observed != result.1 {
                    refreshAgain = true
                    return
                }
                configuration = result.0
                revision = result.1
            }
            stopFallback()
            apply(status)
            return
        } catch {
            guard !Task.isCancelled else { return }
            if service != .unavailable { service = .unavailable }
            if automatic != nil { automatic = nil }
            startFallback()
        }
        publishQuick()
    }

    private func apply(_ status: RuntimeStatus) {
        let nextService: ServiceAvailability = status.mode == .active ? .active : .observing
        if nextService != service { service = nextService }
        if automatic != status.automaticMounting { automatic = status.automaticMounting }
        if let configuration {
            publishRows(configuration: configuration, snapshots: status.mounts,
                        operations: status.activeOperations, runtime: status)
        }
        let nextActivity = status.activity.map {
            ManagerActivity(id: $0.id, timestamp: $0.timestamp, mount: $0.mount, message: $0.message,
                            automatic: $0.automatic, cause: $0.cause)
        }
        if nextActivity != activity { activity = nextActivity }
        publishQuick()
    }

    private func publishRows(configuration: NativeConfiguration, snapshots: [MountSnapshot],
                             operations: [RuntimeOperation] = [], runtime: RuntimeStatus? = nil) {
        let next = Self.withPermissions(configuration.mounts.map { spec in
            let profile = configuration.profile(for: spec.id)
            let operation = operations.first { $0.mount == spec.id }
            let fallbackName = URL(fileURLWithPath: spec.mountPoint).lastPathComponent
            let snapshot = snapshots.first { $0.id == spec.id }
            let engine: String
            switch spec.backend {
            case .smb: engine = "NetFS"
            case .apfsImage: engine = "DiskImages2"
            case .rclone:
                if profile?.engine == .rcloneNFS { engine = "Rclone NFS" }
                else if profile?.engine == .rcloneFUSE { engine = "Rclone FUSE" }
                else { engine = "Rclone" }
            }
            return VolumeRow(spec: spec, name: profile?.displayName ?? fallbackName,
                             enabled: profile?.enabled ?? true, engine: engine, snapshot: snapshot,
                             operationID: operation?.id, mutation: operation?.mutation,
                             recovery: runtime?.details(for: spec.id))
        })
        if next != rows { rows = next }
    }

    /// Evaluate the runtime's own safety gate against the published snapshots. Stale or
    /// missing evidence fails closed, exactly as the coordinator treats it.
    static func withPermissions(_ rows: [VolumeRow]) -> [VolumeRow] {
        let rows = rows.map { original in
            var row = original
            row.permitted = []
            return row
        }
        guard let topology = try? Topology(rows.map(\.spec)) else { return rows }
        // Match the runtime journal, including siblings sharing the same backing volume.
        let busy = rows.reduce(into: Set<MountID>()) { scope, row in
            if row.operationID != nil || row.mutation != nil {
                scope.formUnion(topology.operationScope(for: row.id))
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let lookup: (MountID) throws -> MountSnapshot = { id in
            guard let row = byID[id], !row.stale, let snapshot = row.snapshot else {
                throw SafetyError.staleObservation(id)
            }
            return snapshot
        }
        return rows.map { row in
            var row = row
            guard row.enabled, busy.isDisjoint(with: topology.operationScope(for: row.id)) else { return row }
            row.permitted = Set([Mutation.mount, .normalUnmount, .normalRemount].filter {
                (try? MountCoordinator.checkSafety($0, for: row.id, in: topology, snapshot: lookup)) != nil
            })
            return row
        }
    }

    private func publishQuick() {
        quick.update(QuickState(service: service, rows: rows.map(QuickVolume.init), automatic: automatic))
    }

    private func startFallback() {
        guard fallbackEngine == nil, let config = try? NativeConfiguration.load() else { return }
        guard let engine = try? ShadowEngine(configuration: config) else { return }
        configuration = config
        publishRows(configuration: config, snapshots: [])
        let events = NativeEvents()
        fallbackEngine = engine
        fallbackEvents = events
        events.start()
        fallbackTasks.append(Task {
            for await event in events.events { await engine.requestRefresh(event) }
        })
        fallbackTasks.append(Task { [weak self] in
            for await state in engine.updates where !state.refreshing {
                guard !Task.isCancelled, let self, self.fallbackEngine === engine, self.service == .unavailable else { return }
                self.fallbackReport = state.report
                self.publishRows(configuration: config, snapshots: state.configuredMounts)
                self.publishQuick()
            }
        })
    }

    private func stopFallback() {
        fallbackTasks.forEach { $0.cancel() }
        fallbackTasks.removeAll()
        fallbackEvents?.stop()
        fallbackEvents = nil
        if let engine = fallbackEngine { Task { await engine.stop() } }
        fallbackEngine = nil
        fallbackReport = nil
    }

    #if DEBUG
    private func configureInterfaceFixture() async {
        fixtureChecks += 1
        let showcase = CommandLine.arguments.contains("--inspect-ui")
        let server = MountID("ui-fixture-smb")
        let archive = MountID("ui-fixture-apfs")
        let cloud = MountID("ui-fixture-cloud")
        let uuid = UUID()
        let specs = [
            MountSpec(id: server, backend: .smb, mountPoint: "/Volumes/Project Share", expectedSource: "//demo@harbor.invalid/Projects"),
            MountSpec(id: archive, backend: .apfsImage, mountPoint: "/Volumes/Media Archive",
                      expectedSource: "/Volumes/Project Share/Archive.sparsebundle",
                      expectedUUID: uuid, dependencies: [server]),
            MountSpec(id: cloud, backend: .rclone, mountPoint: "/Volumes/Team Cloud", expectedSource: "example:cloud")
        ]
        let config = NativeConfiguration(mounts: specs)
        guard let topology = try? config.topology() else { return }
        let coordinator = MountCoordinator(topology: topology)
        _ = try? await coordinator.observe(server, Observation(
            presence: .mounted, filesystem: "smbfs", source: specs[0].expectedSource,
            probe: .passed, filesystemID: FilesystemID(1, 100),
            capacity: VolumeCapacity(totalBytes: 2_000_000_000_000, availableBytes: 1_240_000_000_000)))
        _ = try? await coordinator.observe(archive, Observation(
            presence: .mounted, filesystem: "apfs", uuid: uuid, verifiedImageIdentity: specs[1].expectedSource,
            probe: showcase ? .passed : .unknown, filesystemID: FilesystemID(1, 101), backendVersion: "DiskImages2",
            capacity: VolumeCapacity(totalBytes: 750_000_000_000, availableBytes: 242_000_000_000)))
        let settings = CommandLine.arguments.contains("--inspect-settings")
        if settings {
            _ = try? await coordinator.observe(cloud, Observation(presence: .absent, handles: .idle, dirtyWrites: .idle))
        } else if showcase {
            _ = try? await coordinator.observe(cloud, Observation(
                presence: .mounted, filesystem: "nfs", source: specs[2].expectedSource,
                probe: .passed, dirtyWrites: .idle, filesystemID: FilesystemID(1, 102),
                capacity: VolumeCapacity(totalBytes: 1_000_000_000_000, availableBytes: 636_000_000_000)))
        } else if fixtureChecks.isMultiple(of: 2) {
            _ = try? await coordinator.observe(cloud, Observation(presence: .mounted, filesystem: "nfs",
                source: specs[2].expectedSource, dirtyWrites: .active, filesystemID: FilesystemID(1, 102)))
        } else {
            _ = try? await coordinator.observe(cloud, Observation(presence: .unknown, failure: .timeout))
        }
        configuration = config
        service = showcase ? .observing : .unavailable
        let snapshots = await coordinator.snapshots()
        let history = RuntimeStatus(mode: .observe, mounts: snapshots, activeOperations: [], automaticMounting: false,
            activity: [RuntimeActivity(mount: cloud, message: "keychainAuthorizationRequired", mutation: .mount)],
            generation: 1)
        publishRows(configuration: config, snapshots: snapshots, runtime: settings ? history : nil)
        publishQuick()
    }
    #endif
}

enum EditorError: LocalizedError {
    case serviceUnavailable, invalidImport, runtime(String), invalidFields(String)

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable: "The storage service could not provide the configuration."
        case .invalidImport: "Select a valid configuration JSON file under 256 KB."
        case .runtime(let message), .invalidFields(let message): message
        }
    }

    static func display(_ error: Error) -> String {
        if let message = (error as? EditorError)?.errorDescription { return message }
        if let message = (error as? SettingsError)?.errorDescription { return message }
        return "The configuration could not be validated or saved."
    }
}
