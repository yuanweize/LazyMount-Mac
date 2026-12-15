import Foundation
import OSLog
import LazyMountCore

public struct EngineReport: Codable, Sendable {
    public let schemaVersion: Int
    public let generation: UInt64
    public let checkedAt: Date
    public let events: [String]
    public let inventoryCounts: [String: Int]
    public let healthCounts: [String: Int]
    public let failureCounts: [String: Int]
    public let stateError: Bool
}

public struct EngineSnapshot: Sendable {
    public let report: EngineReport
    public let inventory: InventorySnapshot?
    public let configuredMounts: [MountSnapshot]
    public let profiles: [MountID: MountSpec]
    public let refreshing: Bool
}

public enum LegacySummary {
    public static func capture() -> [String: Int]? {
        let directory = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support/LazyMount", isDirectory: true)
        struct Entry: Decodable { let state: String }
        let fd: Int32
        do { fd = try PrivateFiles.directory(directory, create: false) }
        catch { return nil }
        defer { close(fd) }
        guard let data = try? PrivateFiles.read("status.json", from: fd),
              let states = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return nil }
        let allowed: Set<String> = ["Healthy", "Verified", "Unknown", "Blocked", "Mounted", "Unmounted",
                                    "Degraded", "Recovering", "Offline"]
        return Dictionary(grouping: states.values, by: { allowed.contains($0.state) ? $0.state : "Other" })
            .mapValues(\.count)
    }
}

public actor StorageMonitor {
    public nonisolated let updates: AsyncStream<EngineSnapshot>
    private let output: AsyncStream<EngineSnapshot>.Continuation
    private let inventory = NativeInventory()
    private let coordinator: MountCoordinator
    private let configuration: NativeConfiguration
    private let specs: [MountSpec]
    private let store: NativeStateStore?
    private let worker: WorkerProcess
    private var backend: (any MountOperationBackend)?
    private let logger = Logger(subsystem: "org.lazymount.native", category: "shadow")
    private var generation: UInt64 = 0
    private struct ProbeRun {
        let id: UUID
        let ticket: ObservationTicket
        var timedOut = false
        var superseded = false
    }
    private var probes = [MountID: ProbeRun]()
    private var probeTasks = [MountID: Task<Void, Never>]()
    private var queued = Set<MountID>()
    private var sessions = [MountID: UInt64]()
    private var suspendedWrites = [MountID: FailureKind]()
    private var lastProbe = [MountID: ContinuousClock.Instant]()
    private var currentInventory: InventorySnapshot?
    private var currentEvents = [String]()
    private var active = false
    private var preparing = false
    private var sources = Set<NativeEvent>()
    private var hasRestoredState = false
    private var stateError = false
    private var stopped = false
    private var launching = false

    public init(configuration: NativeConfiguration, store: NativeStateStore? = nil,
                worker: WorkerProcess = WorkerProcess(), coordinator: MountCoordinator? = nil,
                backend: (any MountOperationBackend)? = nil) throws {
        let topology = try configuration.topology()
        self.coordinator = coordinator ?? MountCoordinator(topology: topology, freshness: .seconds(90))
        self.configuration = configuration
        specs = configuration.mounts
        self.store = store
        self.worker = worker
        self.backend = backend
        let stream = AsyncStream<EngineSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = stream.stream
        output = stream.continuation
    }

    public func requestRefresh(_ event: NativeEvent = .manual) {
        guard !stopped else { return }
        sources.insert(event)
        guard !active else { return }
        active = true
        Task { await run() }
    }

    public func stop() {
        stopped = true
        backend = nil // A cancelled debounce task must not retain the production lease.
        sources.removeAll()
        probeTasks.values.forEach { $0.cancel() }
        probeTasks.removeAll()
        probes.removeAll()
        queued.removeAll()
        output.finish()
    }

    private func run() async {
        if !hasRestoredState {
            hasRestoredState = true
            do { _ = try await store?.recover() }
            catch { stateError = true }
        }
        while !stopped && !sources.isEmpty {
            try? await Task.sleep(for: .milliseconds(300))
            guard !stopped else { return }
            let batch = sources
            currentEvents = batch.map(\.rawValue).sorted()
            sources.removeAll()
            generation &+= 1
            preparing = true
            let previous = currentInventory
            currentInventory = try? await inventory.capture()
            for spec in specs {
                guard !stopped else { return }
                let old = previous?.mounts.filter { $0.mountPoint == spec.mountPoint }
                let new = currentInventory?.mounts.filter { $0.mountPoint == spec.mountPoint }
                let inventoryChanged = old != new
                let interval = min(60, configuration.profile(for: spec.id)?.checkIntervalSeconds ?? 60)
                let due = lastProbe[spec.id].map { $0.duration(to: .now) >= .seconds(interval) } ?? true
                let backingChanged = specs.contains { parent in
                    spec.dependencies.contains(parent.id) &&
                    previous?.mounts.filter { $0.mountPoint == parent.mountPoint } !=
                        currentInventory?.mounts.filter { $0.mountPoint == parent.mountPoint }
                }
                let retryRemote = batch.contains(.wake) || batch.contains(.networkChanged) || backingChanged
                if due || retryRemote || batch.contains(.retryProbe) || inventoryChanged {
                    suspendedWrites.removeValue(forKey: spec.id)
                }
                if inventoryChanged || retryRemote {
                    if probes[spec.id] != nil { probes[spec.id]?.superseded = true }
                    if lastProbe[spec.id] != nil {
                        _ = try? await coordinator.observe(spec.id, Observation(presence: .unknown))
                    }
                }
                if inventoryChanged || retryRemote || due || batch.contains(.manual) || batch.contains(.retryProbe) {
                    if probes[spec.id] == nil || probes[spec.id]?.superseded == true {
                        queued.insert(spec.id)
                    }
                }
            }
            await launchProbes()
            preparing = false
            await publishCurrent()
        }
        active = false
    }

    private func launchProbes() async {
        guard !launching else { return }
        launching = true
        defer { launching = false }
        for spec in specs where !stopped && probes.count < 4 && probes[spec.id] == nil && queued.contains(spec.id) {
            // Reserve capacity before yielding to the coordinator. Other probe
            // completions cannot enqueue the same target in the meantime.
            queued.remove(spec.id)
            guard let ticket = try? await coordinator.beginObservation(spec.id), !stopped else { continue }
            let probe = ProbeRun(id: UUID(), ticket: ticket)
            probes[spec.id] = probe
            lastProbe[spec.id] = .now
            let endpoint = configuration.rcloneEndpoints?[spec.id.rawValue]
            probeTasks[spec.id] = Task { await consume(spec, endpoint: endpoint, run: probe) }
        }
    }

    private func consume(_ spec: MountSpec, endpoint: RcloneEndpoint?, run: ProbeRun) async {
        guard !stopped else { return }
        if let backend {
            let result: Observation?
            if let provider = backend as? ProductionMountBackend {
                result = try? await provider.monitor(spec.id, allowWrite: suspendedWrites[spec.id] == nil)
            }
            else { result = try? await backend.observe(spec.id) }
            var observation = result ?? Observation(presence: .unknown, failure: .unknown)
            if let cause = suspendedWrites[spec.id], observation.presence == .mounted, observation.failure == .none {
                // A fresh read cannot clear a prior failed write. No old timestamps or identities are reused.
                observation = observation.holdingWriteFailure(cause)
            }
            await complete(spec, run: run, observation: observation)
            return
        }
        for await event in worker.run(IORequest.observe(spec, endpoint), timeout: .seconds(8), reply: IOReply.self) {
            guard probes[spec.id]?.id == run.id else { return }
            switch event {
            case .timedOut:
                probes[spec.id]?.timedOut = true
                if probes[spec.id]?.superseded == false {
                    let cached = currentInventory?.mounts.filter { $0.mountPoint == spec.mountPoint } ?? []
                    let value = cached.count == 1 ? cached.first : nil
                    _ = try? await coordinator.observe(run.ticket, Observation(
                        presence: value == nil ? .unknown : .mounted,
                        filesystem: value?.filesystem, source: value?.source, failure: .timeout,
                        filesystemID: value?.filesystemID))
                }
                await publishCurrent()
            case .exited(let result):
                let observation = (try? result.get().observation)
                    ?? Observation(presence: .unknown, failure: .unknown)
                await complete(spec, run: run, observation: observation)
            }
        }
    }

    private func complete(_ spec: MountSpec, run: ProbeRun, observation: Observation) async {
        guard let probe = probes[spec.id], probe.id == run.id else { return }
        probes.removeValue(forKey: spec.id)
        probeTasks.removeValue(forKey: spec.id)
        if !probe.superseded && spec.backend == .apfsImage && (observation.writeProbe == .failed ||
            [.timeout, .staleHandle, .io, .invalidArgument, .capacity].contains(observation.failure)) {
            suspendedWrites[spec.id] = observation.failure
        }
        if !probe.timedOut, !probe.superseded {
            if (try? await coordinator.observe(run.ticket, observation)) != nil, spec.backend == .smb {
                let prior = sessions[spec.id]
                sessions[spec.id] = observation.smbReconnectCount
                if (prior != nil && prior != observation.smbReconnectCount) || observation.smbReconnectCount == nil ||
                    observation.presence != .mounted || observation.failure != .none || observation.probe != .passed {
                    for image in specs where image.backend == .apfsImage && image.dependencies.contains(spec.id) {
                        suspendedWrites.removeValue(forKey: image.id)
                        probes[image.id]?.superseded = true
                        queued.insert(image.id)
                        _ = try? await coordinator.observe(image.id, Observation(presence: .unknown))
                    }
                }
            }
        }
        await launchProbes()
        await publishCurrent()
    }

    private func publishCurrent() async {
        await publish(generation, currentEvents, currentInventory,
                      refreshing: preparing || launching || (!queued.isEmpty && probes.count < 4) ||
                        probes.values.contains { !$0.timedOut })
    }

    private func publish(_ revision: UInt64, _ events: [String], _ mounts: InventorySnapshot?,
                         refreshing: Bool) async {
        guard !stopped, revision == generation else { return }
        let snapshots = await coordinator.snapshots()
        guard !stopped, revision == generation else { return }
        func report() -> EngineReport {
            EngineReport(schemaVersion: 1, generation: revision, checkedAt: mounts?.capturedAt ?? Date(),
                         events: events, inventoryCounts: mounts?.counts ?? [:],
                         healthCounts: Dictionary(grouping: snapshots, by: { $0.health.rawValue }).mapValues(\.count),
                         failureCounts: Dictionary(grouping: snapshots.filter { $0.observation.failure != .none },
                                                   by: { $0.observation.failure.rawValue }).mapValues(\.count),
                         stateError: stateError)
        }
        if !refreshing, !stateError, let store {
            do { try await store.save(report()) }
            catch { stateError = true }
        }
        guard !stopped, revision == generation else { return }
        output.yield(EngineSnapshot(report: report(), inventory: mounts, configuredMounts: snapshots,
                                    profiles: Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0) }),
                                    refreshing: refreshing))
        if !refreshing {
            logger.info("Shadow reconciliation \(revision, privacy: .public); mounted entries \(mounts?.mounts.count ?? 0, privacy: .public)")
        }
    }
}

public typealias ShadowEngine = StorageMonitor
