import Darwin
import Foundation
import LazyMountCore
import OSLog

public enum OperationReconciliation: String, Codable, Equatable, Sendable {
    case notStarted, confirmed, unresolved
}

private actor ObservationFlight {
    struct Flight {
        var callbacks: [CheckedContinuation<Observation?, Never>]
        var timedOut = false
        var task: Task<Void, Never>?
    }

    private var flights: [MountID: Flight] = [:]
    private let worker: WorkerProcess

    init(worker: WorkerProcess) { self.worker = worker }

    func acquire(_ request: ProductionRead, authority: ProductionAuthority? = nil) async -> Observation? {
        await withCheckedContinuation { waiter in
            if var current = flights[request.id] {
                if current.timedOut {
                    waiter.resume(returning: Observation(presence: .unknown, failure: .timeout))
                } else {
                    current.callbacks.append(waiter)
                    flights[request.id] = current
                }
                return
            }
            flights[request.id] = Flight(callbacks: [waiter], task: Task { await consume(request, authority: authority) })
        }
    }

    func stop() {
        flights.values.forEach { $0.task?.cancel() }
    }

    private func consume(_ request: ProductionRead, authority: ProductionAuthority?) async {
        for await event in worker.run(IORequest.productionRead(request), timeout: .seconds(8), reply: IOReply.self, authority: authority) {
            switch event {
            case .timedOut:
                guard var current = flights[request.id] else { continue }
                let observation = Observation(presence: .unknown, failure: .timeout)
                current.callbacks.forEach { $0.resume(returning: observation) }
                current.callbacks.removeAll()
                current.timedOut = true
                flights[request.id] = current
            case .exited(let result):
                finish(request.id, with: (try? result.get())?.observation)
            }
        }
        finish(request.id, with: nil)
    }

    private func finish(_ id: MountID, with result: Observation?) {
        flights.removeValue(forKey: id)?.callbacks.forEach { $0.resume(returning: result) }
    }
}

public struct ProductionMountBackend: MountOperationBackend {
    private let configuration: NativeConfiguration
    private let authority: ProductionAuthority?
    private let worker: WorkerProcess
    private let reads: ObservationFlight
    private let monitorReads: ObservationFlight
    private let stateDirectory: URL
    private let revision: String?

    public init(configuration: NativeConfiguration, authority: ProductionAuthority? = nil,
                worker: WorkerProcess = WorkerProcess(), stateDirectory: URL = NativeConfiguration.directory,
                revision: String? = nil) {
        self.configuration = configuration
        self.authority = authority
        self.worker = worker
        self.reads = ObservationFlight(worker: worker)
        self.monitorReads = ObservationFlight(worker: worker)
        self.stateDirectory = stateDirectory
        self.revision = revision
    }

    private func version() throws -> String {
        if let revision { return revision }
        let current = try NativeConfigurationStore(directory: stateDirectory).load()
        // The lock-bearing runtime normally supplies the on-disk revision.
        // For direct use, first compare the topology against disk.
        guard current.configuration.mounts == configuration.mounts else {
            throw ProductionBackendError.configurationChanged
        }
        return current.revision
    }

    public func createDiskImage(_ plan: DiskImageCreationPlan) async throws -> DiskImageCreationReceipt {
        guard let authority, authority.directory == stateDirectory else { throw ProductionBackendError.unauthorized }
        let request = DiskImageCreationWork(plan: plan, configurationRevision: try version(),
                                        directory: stateDirectory.path, writer: authority.writerProof)
        #if DEBUG
        var work = request
        if authority.writerProof.disposable, plan.smbBacking != nil {
            work.fixturePassword = ProcessInfo.processInfo.environment["LAZYMOUNT_SAMBA_FIXTURE_PASSWORD"]
        }
        #else
        let work = request
        #endif
        for await event in worker.run(.createDiskImage(work), timeout: .seconds(60), reply: IOReply.self,
                                      authority: authority) {
            // A timed-out worker retains the lease. Wait for its definitive
            // exit before permitting any other storage operation.
            if case .exited(let result) = event {
                guard let reply = try? result.get() else { throw ProductionBackendError.operationRecoveryRequired }
                if let error = reply.production?.error { throw error }
                if let receipt = reply.createdImage { return receipt }
                throw ProductionBackendError.operationRecoveryRequired
            }
        }
        throw ProductionBackendError.operationRecoveryRequired
    }

    public func observe(_ id: MountID) async throws -> Observation {
        try await observe(id, inspectHandles: true)
    }

    func monitor(_ id: MountID, allowWrite: Bool = true) async throws -> Observation {
        try await observe(id, inspectHandles: false, allowWrite: allowWrite)
    }

    private func observe(_ id: MountID, inspectHandles: Bool, allowWrite: Bool = false) async throws -> Observation {
        guard configuration.mounts.contains(where: { $0.id == id }) else { throw SafetyError.unknownMount }
        let probeOwner = allowWrite && !inspectHandles && configuration.mounts.contains {
            $0.id == id && $0.backend == .apfsImage && $0.readOnly != true
        } && configuration.profile(for: id)?.enabled == true ? authority : nil
        let request = ProductionRead(id: id, revision: try version(), directory: stateDirectory.path,
                                     inspectHandles: inspectHandles, writer: probeOwner?.writerProof,
                                     probeDeadline: ProcessInfo.processInfo.systemUptime + 8)
        let flight = inspectHandles ? reads : monitorReads
        guard let value = await flight.acquire(request, authority: probeOwner) else { throw ProductionBackendError.configurationChanged }
        return value
    }

    public func stopObservations() async {
        await reads.stop()
        await monitorReads.stop()
    }

    public func interrupted(_ id: MountID) throws -> (UUID, Mutation)? {
        try ProductionWorker.interrupted(id, state: stateDirectory, revision: version())
    }

    public func execute(_ lease: OperationLease, expected: Observation) -> AsyncStream<MutationProgress> {
        AsyncStream { stream in
            guard let authority, authority.directory == stateDirectory else {
                stream.yield(.exited(.failure(ProductionBackendError.unauthorized)))
                stream.finish()
                return
            }
            let timeout = configuration.mounts.first { $0.id == lease.mount }?.backend == .apfsImage ? 120 : 20
            var request: ProductionMutation
            do {
                let read = ProductionRead(id: lease.mount, revision: try version(), directory: stateDirectory.path,
                                          probeDeadline: ProcessInfo.processInfo.systemUptime + Double(timeout))
                request = ProductionMutation(read: read, operation: lease.mutation.rawValue, operationID: lease.id,
                                             expectedID: expected.filesystemID, writer: authority.writerProof)
                #if DEBUG
                if authority.writerProof.disposable {
                    request.fixture = ProcessInfo.processInfo.environment["LAZYMOUNT_SAMBA_FIXTURE_PASSWORD"]
                }
                #endif
            } catch {
                stream.yield(.exited(.failure(error)))
                stream.finish()
                return
            }
            Task { [request] in
                // A long or cancelled UI request has no effect on this worker.
                for await event in worker.run(IORequest.productionMutation(request), timeout: .seconds(timeout),
                                              reply: IOReply.self, authority: authority) {
                    switch event {
                    case .timedOut:
                        stream.yield(.timedOut)
                    case .exited(let result):
                        stream.yield(.exited(Result {
                            // A lost worker reply cannot establish where the
                            // command stopped, even when its process exited.
                            guard let reply = (try? result.get())?.production else {
                                throw ProductionBackendError.operationRecoveryRequired
                            }
                            if let failure = reply.error { throw failure }
                            if let receipt = reply.receipt { stream.yield(.verifiedWrite(receipt)) }
                        }))
                    }
                }
                stream.finish()
            }
        }
    }

    public func reconcile(_ id: MountID, mutation: Mutation, operationID: UUID) async -> OperationReconciliation {
        guard let authority, authority.directory == stateDirectory, let version = try? version()
        else { return .unresolved }
        let read = ProductionRead(id: id, revision: version, directory: stateDirectory.path)
        let request = ProductionMutation(read: read, operation: mutation.rawValue, operationID: operationID,
                                         expectedID: nil, writer: authority.writerProof)
        var expired = false
        for await event in worker.run(.reconcileMutation(request), timeout: .seconds(12), reply: IOReply.self,
                                      authority: authority) {
            switch event {
            case .timedOut: expired = true
            case .exited(let result):
                let reply = (try? result.get())?.production
                return expired ? .unresolved : reply?.reconciliation ?? .unresolved
            }
        }
        return .unresolved
    }
}

struct ProductionRead: Codable, Sendable {
    let id: MountID
    let revision: String
    let directory: String
    var inspectHandles: Bool? = nil
    var writer: WriterProof? = nil
    var probeDeadline: TimeInterval? = nil

    var stateURL: URL { URL(fileURLWithPath: directory, isDirectory: true) }

    func load() throws -> (NativeConfiguration, Topology, MountSpec) {
        let snapshot = try NativeConfigurationStore(directory: stateURL).load()
        guard snapshot.revision == revision else { throw ProductionBackendError.configurationChanged }
        let topology = try snapshot.configuration.topology()
        guard let spec = topology.mounts[id] else { throw SafetyError.unknownMount }
        return (snapshot.configuration, topology, spec)
    }
}

struct ProductionMutation: Codable, Sendable {
    let read: ProductionRead
    let operation: String
    let operationID: UUID
    let expectedID: FilesystemID?
    let writer: WriterProof
    var fixture: String? = nil
}

struct ProductionReply: Codable, Sendable {
    let error: ProductionBackendError?
    var reconciliation: OperationReconciliation? = nil
    var receipt: Observation? = nil
}

/// Kept at the OS boundary inside the on-demand helper. The write lease and
/// per-operation journal cover disk commands and normal OS unmount callbacks.
enum ProductionWorker {
    private static let logger = Logger(subsystem: "org.lazymount.native", category: "worker")

    private struct Journal: Codable {
        enum Phase: String, Codable { case running, completed, blocked }
        let operation: UUID
        let mount: MountID
        let action: String
        let phase: Phase
        let updatedAt: Date
        let error: ProductionBackendError?
        let configurationRevision: String?
    }

    static func interrupted(_ id: MountID, state: URL, revision: String) throws -> (UUID, Mutation)? {
        let directory = try PrivateFiles.directory(state, create: false)
        defer { close(directory) }
        guard let bytes = try PrivateFiles.read("operation-\(id.rawValue).json", from: directory) else { return nil }
        let prior = try JSONDecoder().decode(Journal.self, from: bytes)
        guard prior.mount == id, prior.phase != .completed, prior.configurationRevision == revision,
              let action = Mutation(rawValue: prior.action) else { return nil }
        return (prior.operation, action)
    }

    static func observe(_ request: ProductionRead) async throws -> Observation {
        let (configuration, topology, spec) = try request.load()
        let directory = try PrivateFiles.directory(request.stateURL, create: false)
        defer { close(directory) }
        guard let writer = request.writer else {
            return await observe(spec, configuration: configuration, state: directory,
                                 inspectHandles: request.inspectHandles ?? true)
        }
        try ProductionAuthority.verify(writer, state: directory, location: request.stateURL)
        guard !writer.disposable || isDisposable(configuration, under: request.stateURL),
              spec.backend == .apfsImage, spec.readOnly != true,
              configuration.profile(for: spec.id)?.enabled == true,
              configuration.profile(for: spec.id)?.engine == .diskImages2 else {
            throw ProductionBackendError.unauthorized
        }
        let scope = topology.operationScope(for: spec.id)
        let locks = try lockScope(scope, in: directory)
        defer { locks.forEach { close($0) } }
        try DiskImageBuilder.verifyNoUnresolvedBackingUse(scope, state: directory)
        try requireCompletedOperations(scope, in: directory)
        _ = try request.load()
        return await observe(spec, configuration: configuration, state: directory,
                             inspectHandles: false, verifyWrite: true, probeDeadline: request.probeDeadline)
    }

    static func mutate(_ request: ProductionMutation) async -> ProductionReply {
        let started = ContinuousClock.now
        let operation = request.operationID.uuidString
        logger.info("Operation \(operation, privacy: .public) entered storage worker")
        do {
            let receipt = try await perform(request)
            logger.notice("Operation \(operation, privacy: .public) completed in \(String(describing: started.duration(to: .now)), privacy: .public)")
            return ProductionReply(error: nil, receipt: receipt)
        } catch {
            let code = classify(error)
            logger.error("Operation \(operation, privacy: .public) failed with \(code.rawValue, privacy: .public)")
            return ProductionReply(error: code)
        }
    }

    /// Inspect a previous intent under the same kernel resource locks. This
    /// only advances the journal after checking the actual postcondition.
    static func reconcile(_ request: ProductionMutation) async -> ProductionReply {
        do {
            guard let mutation = Mutation(rawValue: request.operation) else { throw ProductionBackendError.unsupported }
            let directory = try PrivateFiles.directory(request.read.stateURL, create: false)
            defer { close(directory) }
            try ProductionAuthority.verify(request.writer, state: directory, location: request.read.stateURL)
            let (config, topology, spec) = try request.read.load()
            if request.writer.disposable {
                guard isDisposable(config, under: request.read.stateURL) else { throw ProductionBackendError.unauthorized }
            }
            let locks = try lockScope(topology.operationScope(for: spec.id), in: directory)
            defer { locks.forEach { close($0) } }
            let name = "operation-\(spec.id.rawValue).json"
            guard let bytes = try PrivateFiles.read(name, from: directory) else {
                return ProductionReply(error: nil, reconciliation: .notStarted)
            }
            let previous = try JSONDecoder().decode(Journal.self, from: bytes)
            guard previous.mount == spec.id else { throw ProductionBackendError.operationRecoveryRequired }
            if previous.operation != request.operationID, previous.phase == .completed {
                return ProductionReply(error: nil, reconciliation: .notStarted)
            }
            guard previous.operation == request.operationID, previous.action == request.operation,
                  previous.configurationRevision == request.read.revision else {
                throw ProductionBackendError.operationRecoveryRequired
            }
            let observation = await observe(spec, configuration: config, state: directory, inspectHandles: true)
            let gone = observation.presence == .absent && observation.failure == .none && observation.dirtyWrites == .idle
            var outcome = OperationReconciliation.confirmed
            if mutation == .normalUnmount {
                guard gone else { throw ProductionBackendError.operationRecoveryRequired }
            } else if spec.backend != .rclone && (gone || observation.resumableAttachment(spec)) {
                // The previous worker exited without completing the attach. Do not claim success.
                outcome = .notStarted
            } else {
                guard matches(spec, observation: observation), observation.probe == .passed, observation.failure == .none,
                      spec.backend != .rclone || observation.dirtyWrites == .idle else {
                    throw ProductionBackendError.operationRecoveryRequired
                }
                // Only settle the attachment here. A new scoped probe must independently prove writes.
            }
            _ = try request.read.load()
            let resolved = Journal(operation: previous.operation, mount: spec.id, action: previous.action,
                                   phase: .completed, updatedAt: Date(), error: nil,
                                   configurationRevision: request.read.revision)
            try PrivateFiles.write(JSONEncoder().encode(resolved), name: name, in: directory, replace: true)
            guard fsync(directory) == 0 else { throw LocalPath.error() }
            return ProductionReply(error: nil, reconciliation: outcome)
        } catch { return ProductionReply(error: classify(error)) }
    }

    private static func lockScope(_ ids: Set<MountID>, in directory: Int32) throws -> [Int32] {
        var acquired: [Int32] = []
        do {
            for id in ids.sorted() {
                acquired.append(try ProductionAuthority.acquire("operation-\(id.rawValue).lock", in: directory))
            }
            return acquired
        } catch {
            acquired.forEach { close($0) }
            throw error
        }
    }

    static func requireCompletedOperations(_ scope: Set<MountID>, in directory: Int32) throws {
        // A crash leaves a durable uncertain record. With overlapping
        // dependencies, no other related mutation may hop around it.
        for id in scope {
            if let bytes = try PrivateFiles.read("operation-\(id.rawValue).json", from: directory) {
                guard try JSONDecoder().decode(Journal.self, from: bytes).phase == .completed
                else { throw ProductionBackendError.operationRecoveryRequired }
            }
        }
    }

    private static func perform(_ request: ProductionMutation) async throws -> Observation? {
        guard let mutation = Mutation(rawValue: request.operation) else { throw ProductionBackendError.unsupported }
        let directory = try PrivateFiles.directory(request.read.stateURL, create: false)
        defer { close(directory) }
        try ProductionAuthority.verify(request.writer, state: directory, location: request.read.stateURL)
        let (config, topology, spec) = try request.read.load()
        if request.writer.disposable {
            guard Self.isDisposable(config, under: request.read.stateURL) else { throw ProductionBackendError.unauthorized }
        }
        guard let profile = config.profile(for: spec.id) else { throw ProductionBackendError.unsupported }
        guard profile.enabled || mutation == .normalUnmount else { throw ProductionBackendError.unauthorized }
        let scope = topology.operationScope(for: spec.id)
        let locks = try lockScope(scope, in: directory)
        defer { locks.forEach { close($0) } }
        try DiskImageBuilder.verifyNoUnresolvedBackingUse(scope, state: directory)

        let journal = "operation-\(spec.id.rawValue).json"
        try requireCompletedOperations(scope, in: directory)
        func record(_ phase: Journal.Phase, error: ProductionBackendError? = nil) throws {
            let info = Journal(operation: request.operationID, mount: spec.id, action: request.operation,
                               phase: phase, updatedAt: Date(), error: error,
                               configurationRevision: request.read.revision)
            try PrivateFiles.write(JSONEncoder().encode(info), name: journal, in: directory, replace: true)
            guard fsync(directory) == 0 else { throw LocalPath.error() }
        }

        let before = await observe(spec, configuration: config, state: directory, inspectHandles: true)
        try requireTarget(before, spec: spec, request: request, mutation: mutation)
        let dependencies = try await validateDependencies(spec, mutation: mutation, configuration: config,
                                                          topology: topology, state: directory)
        let boundary = await observe(spec, configuration: config, state: directory, inspectHandles: true)
        try requireTarget(boundary, spec: spec, request: request, mutation: mutation)
        try ProductionAuthority.verify(request.writer, state: directory, location: request.read.stateURL)
        _ = try request.read.load()
        var fixture: String?
        #if DEBUG
        if request.writer.disposable && spec.backend == .smb { fixture = request.fixture }
        #endif
        var operationStarted = false
        func startMutation() throws {
            try ProductionAuthority.verify(request.writer, state: directory, location: request.read.stateURL)
            _ = try request.read.load()
            if operationStarted { return }
            try record(.running)
            operationStarted = true
        }
        do {
            var fallback = false
            if mutation == .normalRemount, spec.backend == .apfsImage, spec.readOnly != true {
                let check = await observe(spec, configuration: config, state: directory, inspectHandles: true,
                                          verifyWrite: true, probeDeadline: request.read.probeDeadline)
                guard matches(spec, observation: check), check.filesystemID == request.expectedID,
                      check.handles == .idle else { throw ProductionBackendError.busy }
                guard check.failure == .none || check.recoverableImage(spec) else {
                    throw ProductionBackendError.unsafeTarget
                }
                fallback = check.recoverableImage(spec)
            }
            if mutation != .mount {
                guard let expectedID = request.expectedID else { throw ProductionBackendError.identityChanged }
                #if DEBUG
                if request.writer.disposable, fallback, spec.backend == .apfsImage,
                   try PrivateFiles.read("fixture-refuse-eject", from: directory) != nil {
                    try startMutation()
                    guard unlinkat(directory, "fixture-refuse-eject", 0) == 0 else { throw LocalPath.error() }
                    throw ProductionBackendError.ordinaryReleaseFailed
                }
                #endif
                try await disconnect(spec, profile: profile, configuration: config, state: directory,
                                     expectedID: expectedID, allowFallback: fallback, beforeMutation: startMutation)
            }
            #if DEBUG
            if request.writer.disposable, fallback, spec.backend == .apfsImage,
               try PrivateFiles.read("fixture-einval", from: directory) != nil {
                guard unlinkat(directory, "fixture-einval", 0) == 0 else { throw LocalPath.error() }
            }
            #endif
            if mutation != .normalUnmount {
                try await connect(spec, profile: profile, configuration: config, state: directory,
                                  stateURL: request.read.stateURL, dependencies: dependencies,
                                  resume: boundary.resumableAttachment(spec), fixture: fixture,
                                  beforeMutation: startMutation)
            }
            let after = await observe(spec, configuration: config, state: directory, inspectHandles: false,
                                      verifyWrite: mutation != .normalUnmount && spec.backend == .apfsImage,
                                      probeDeadline: request.read.probeDeadline)
            switch mutation {
            case .normalUnmount:
                guard after.presence == .absent else { throw ProductionBackendError.identityChanged }
            case .mount, .normalRemount:
                guard matches(spec, observation: after), after.failure == .none, after.probe == .passed,
                      spec.backend != .apfsImage || spec.readOnly == true || after.writeProbe == .passed else { throw ProductionBackendError.identityChanged }
            }
            try record(.completed)
            return after.writeProbe == .passed ? after : nil
        } catch {
            if operationStarted {
                let code = classify(error)
                if [.ordinaryReleaseFailed, .releaseFailed, .offlineCheckFailed, .repairFailed].contains(code) {
                    try record(.completed, error: code)
                    throw code
                }
                try? record(.blocked, error: classify(error))
                logger.error("Unresolved OS operation \(request.operationID.uuidString, privacy: .public): \(classify(error).rawValue, privacy: .public)")
                throw ProductionBackendError.operationRecoveryRequired
            }
            throw error
        }
    }

    static func isDisposable(_ configuration: NativeConfiguration, under directory: URL) -> Bool {
        guard ProductionAuthority.disposablePath(directory) else { return false }
        let prefix = directory.path + "/"
        return configuration.mounts.allSatisfy { mount in
            guard mount.mountPoint.hasPrefix(prefix) else { return false }
            switch mount.backend {
            case .apfsImage:
                return mount.expectedSource?.hasPrefix(prefix) == true
            case .rclone:
                guard let profile = configuration.profile(for: mount.id), profile.engine == .rcloneNFS,
                      profile.provider == .local, let rclone = profile.rclone,
                      rclone.executable.hasPrefix(prefix), rclone.cachePath.hasPrefix(prefix),
                      rclone.configPath == prefix + "rclone-fixture.conf",
                      rclone.remote == "fixture:" + prefix + "remote",
                      let state = try? PrivateFiles.directory(directory, create: false) else { return false }
                defer { close(state) }
                guard let bytes = try? PrivateFiles.read("rclone-fixture.conf", from: state) else { return false }
                return bytes == Data("[fixture]\ntype = local\n".utf8)
            case .smb:
                // Disposable authority is only issued in DEBUG. This fixture
                // can name one authenticated loopback Samba share on a high
                // port, and never an existing production account or volume.
                guard let profile = configuration.profile(for: mount.id), profile.engine == .netFS,
                      let smb = profile.smb, smb.host == "127.0.0.1", smb.port > 1024,
                      smb.share == "lazymountfixture", smb.account == "lazymountfixture",
                      smb.credential == nil else { return false }
                return mount.mountPoint == prefix + "smb" && smb.matches(mount.expectedSource)
            }
        }
    }

    private static func requireTarget(_ observation: Observation, spec: MountSpec, request: ProductionMutation,
                                      mutation: Mutation) throws {
        if mutation == .mount {
            guard request.expectedID == nil, (observation.presence == .absent && observation.failure == .none) || observation.resumableAttachment(spec) else {
                throw ProductionBackendError.unsafeTarget
            }
        } else {
            guard matches(spec, observation: observation), let expected = request.expectedID,
                  observation.filesystemID == expected, observation.failure == .none || (mutation == .normalRemount && observation.recoverableImage(spec)) else {
                throw ProductionBackendError.identityChanged
            }
        }
        guard observation.handles == .idle else { throw ProductionBackendError.busy }
        guard observation.dirtyWrites == .idle else { throw ProductionBackendError.pendingWrites }
    }

    static func validateDependencies(_ spec: MountSpec, mutation: Mutation, configuration: NativeConfiguration,
                                             topology: Topology, state: Int32,
                                             checkingMount: Bool = true) async throws -> [MountID: FilesystemID] {
        var dependencies: [MountID: FilesystemID] = [:]
        for id in topology.descendants(of: spec.id).sorted() where checkingMount {
            guard let child = topology.mounts[id] else { throw ProductionBackendError.dependencyChanged }
            let observation = await observe(child, configuration: configuration, state: state, inspectHandles: false)
            if mutation == .mount, observation.permitsBackingMount(spec, image: child) { continue }
            guard observation.presence == .absent, observation.failure == .none, observation.dirtyWrites == .idle
            else { throw ProductionBackendError.dependencyChanged }
        }
        if mutation != .normalUnmount {
            for id in topology.ancestors(of: spec.id).sorted() {
                guard let parent = topology.mounts[id] else { throw ProductionBackendError.dependencyChanged }
                let observation = await observe(parent, configuration: configuration, state: state, inspectHandles: false)
                if spec.backend == .apfsImage && parent.backend == .smb && spec.readOnly != true &&
                    (parent.readOnly == true || observation.smbReconnectCount == nil) {
                    throw ProductionBackendError.transportUnavailable
                }
                guard matches(parent, observation: observation), observation.probe == .passed, observation.failure == .none,
                      let idValue = observation.filesystemID else { throw ProductionBackendError.dependencyChanged }
                dependencies[id] = idValue
            }
        }
        return dependencies
    }

    static func matches(_ spec: MountSpec, observation: Observation) -> Bool {
        guard observation.presence == .mounted, observation.failure != .identityMismatch,
              observation.filesystemID != nil, let type = observation.filesystem,
              spec.allowedFileSystems.contains(type)
        else { return false }
        if spec.backend == .apfsImage {
            return observation.uuid == spec.expectedUUID && observation.verifiedImageIdentity == spec.expectedSource
        }
        return observation.source == spec.expectedSource
    }

    static func classify(_ error: Error) -> ProductionBackendError {
        if let error = error as? ProductionBackendError { return error }
        if let error = error as? NetFSError, [EAUTH, -25300, -25308, -25293].contains(error.status) {
            return .authenticationUnavailable
        }
        if let error = error as? NetFSError, [EPERM, EACCES].contains(error.status) { return .permissionDenied }
        if let error = error as? NetFSError, [ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNREFUSED, ETIMEDOUT].contains(error.status) {
            return .transportUnavailable
        }
        switch LocalPath.failure(error) {
        case .busy: return .busy
        case .identityMismatch: return .identityChanged
        case .transport: return .transportUnavailable
        case .permission: return .permissionDenied
        case .capacity: return .capacityExceeded
        default: return .unsuccessful
        }
    }
}
