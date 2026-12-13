import Foundation
import Darwin
import Security
import LazyMountCore

enum IORequest: Codable, Sendable {
    case observe(MountSpec, RcloneEndpoint?)
    case productionRead(ProductionRead)
    case credentialAvailability(ProductionRead)
    case authorizeExisting(ProductionRead)
    case prepareSMBCredential(SMBProfile, String?)
    case discardSMBCredential(CredentialReference)
    case attachedDiskImage(String)
    case createDiskImage(DiskImageCreationWork)
    case freshSMBCredentialSession(ProductionRead, CredentialReference?)
    case productionMutation(ProductionMutation)
    case reconcileMutation(ProductionMutation)
    case fixture(FixtureRequest)
    case liveWorkload(MountSpec, [MountSpec], Bool)

    var readOnly: Bool {
        switch self {
        case .observe, .productionRead, .credentialAvailability, .authorizeExisting, .attachedDiskImage: true
        case .createDiskImage, .discardSMBCredential, .prepareSMBCredential, .fixture, .liveWorkload,
                .productionMutation, .reconcileMutation, .freshSMBCredentialSession: false
        }
    }
}

struct IOReply: Codable, Sendable {
    let observation: Observation?
    let fixture: FixtureResult?
    let liveWorkload: LiveValidationReport?
    let production: ProductionReply?
    let attachedImage: AttachedImageIdentity?
    let credentialReference: CredentialReference?
    let createdImage: DiskImageCreationReceipt?

    init(observation: Observation? = nil, fixture: FixtureResult? = nil,
         liveWorkload: LiveValidationReport? = nil, production: ProductionReply? = nil,
         attachedImage: AttachedImageIdentity? = nil, credentialReference: CredentialReference? = nil,
         createdImage: DiskImageCreationReceipt? = nil) {
        self.observation = observation
        self.fixture = fixture
        self.liveWorkload = liveWorkload
        self.production = production
        self.attachedImage = attachedImage
        self.credentialReference = credentialReference
        self.createdImage = createdImage
    }
}

public enum IOWorkerEntry {
    public static func run() async throws {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 8193 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= 8192 else { throw ToolError.invalidReply }
        }
        let request = try JSONDecoder().decode(IORequest.self, from: data)
        if request.readOnly {
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
        }
        // The login Keychain still uses the macOS file-backed implementation.
        // LAContext handles item authentication, while this worker-local
        // setting also suppresses legacy file-backed ACL prompts.
        switch request {
        case .prepareSMBCredential(_, nil), .authorizeExisting:
            break // Only explicit foreground Keychain requests.
        default: try disableInteractiveKeychain()
        }
        let reply: IOReply
        switch request {
        case .observe(let spec, let endpoint):
            reply = IOReply(observation: await WorkerObservation.capture(spec, endpoint: endpoint), fixture: nil, liveWorkload: nil)
        case .productionRead(let request):
            if let observation = try? await ProductionWorker.observe(request) {
                reply = IOReply(observation: observation)
            } else {
                reply = IOReply(production: ProductionReply(error: .configurationChanged))
            }
        case .authorizeExisting(let request):
            do {
                let (config, _, spec) = try request.load()
                guard request.stateURL.path == NativeConfiguration.directory.path, spec.backend == .smb,
                      let profile = config.profile(for: spec.id)?.smb, let ref = profile.credential,
                      SMBCredentialProvisioning.applies(ref, to: profile) else { throw ProductionBackendError.unauthorized }
                _ = try Keychain.password(service: ref.service, account: ref.account, allowInteraction: true)
                reply = IOReply(production: ProductionReply(error: nil))
            } catch {
                reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error)))
            }
        case .credentialAvailability(let request):
            do {
                let (configuration, _, spec) = try request.load()
                guard spec.backend == .smb, let smb = configuration.profile(for: spec.id)?.smb else {
                    throw ProductionBackendError.unsupported
                }
                if let credential = smb.credential {
                    _ = try Keychain.password(service: credential.service, account: credential.account)
                } else {
                    _ = try Keychain.smbPassword(host: smb.host, port: smb.port, share: smb.share, account: smb.account)
                }
                reply = IOReply(production: ProductionReply(error: nil))
            } catch {
                reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error)))
            }
        case .freshSMBCredentialSession(let request, let candidate):
            do {
                try await CredentialAvailability.verifyFreshSession(request, candidate: candidate)
                reply = IOReply(production: ProductionReply(error: nil))
            } catch {
                reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error)))
            }
        case .prepareSMBCredential(let profile, let password):
            do {
                reply = IOReply(credentialReference: try SMBCredentialProvisioning.store(password, for: profile))
            } catch {
                reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error)))
            }
        case .discardSMBCredential(let reference):
            do {
                try SMBCredentialProvisioning.discard(reference)
                reply = IOReply()
            } catch {
                reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error)))
            }
        case .attachedDiskImage(let path):
            guard LocalPath.canonical(path), path.utf8.count <= 4096 else {
                throw ProductionBackendError.unsafeTarget
            }
            let image = try DiskImages.identity(path: path, pin: nil)
            reply = IOReply(attachedImage: image.map { AttachedImageIdentity(uuid: $0.uuid, backend: $0.backend) })
        case .createDiskImage(let work):
            do { reply = IOReply(createdImage: try await DiskImageBuilder.create(work)) }
            catch { reply = IOReply(production: ProductionReply(error: ProductionWorker.classify(error))) }
        case .productionMutation(let request):
            reply = IOReply(production: await ProductionWorker.mutate(request))
        case .reconcileMutation(let request):
            reply = IOReply(production: await ProductionWorker.reconcile(request))
        case .fixture(let spec):
            reply = IOReply(observation: nil, fixture: await FixtureWorker.run(spec), liveWorkload: nil)
        case .liveWorkload(let spec, let dependencies, let compact):
            reply = IOReply(observation: nil, fixture: nil,
                            liveWorkload: await LiveWorkload.execute(spec, dependencies: dependencies, compact: compact))
        }
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(reply))
    }

    private static func disableInteractiveKeychain() throws {
        let status = SecKeychainSetUserInteractionAllowed(false)
        guard status == errSecSuccess else { throw NetFSError(status: status) }
    }
}

enum WorkerObservation {
    static func capture(_ spec: MountSpec, endpoint: RcloneEndpoint? = nil) async -> Observation {
        do {
            let inventory = try await NativeInventory().capture()
            let matches = inventory.mounts.filter { $0.mountPoint == spec.mountPoint }
            guard matches.count <= 1 else { return Observation(presence: .unknown, failure: .identityMismatch) }
            guard let mount = matches.first else { return try absent(spec, inventory: inventory) }
            let identity: DiskIdentity?
            if spec.backend == .apfsImage, mount.filesystem == "apfs",
               let path = spec.expectedSource, let pin = spec.expectedUUID,
               let verified = try DiskImages.identity(path: path, pin: pin),
               verified.mountPoint == mount.mountPoint, "/dev/" + verified.volume == mount.source {
                identity = verified
            } else {
                identity = nil
            }
            let equivalentSMB = spec.backend == .smb && spec.expectedSource.map {
                SMBIdentity.equivalent(mount.source, $0)
            } == true
            let verified = spec.allowedFileSystems.contains(mount.filesystem)
                && (spec.backend == .apfsImage ? identity != nil : equivalentSMB || mount.source == spec.expectedSource)
            let observedSource = equivalentSMB ? spec.expectedSource : mount.source
            guard verified else {
                return result(mount, .unknown, .identityMismatch)
            }
            let probe: Probe
            let failure: FailureKind
            let capacity: VolumeCapacity?
            do {
                let fd = try LocalPath.openDirectory(mount.mountPoint)
                defer { close(fd) }
                guard try LocalPath.filesystemID(fd) == mount.filesystemID else {
                    return result(mount, .unknown, .identityMismatch)
                }
                _ = try LocalPath.isEmpty(fd) // at most the first non-dot entry
                // Only directory readability. Mutation and write-back evidence are separate.
                probe = .passed
                failure = .none
                capacity = try? LocalPath.volumeCapacity(fd)
            } catch {
                probe = .failed
                failure = LocalPath.failure(error)
                capacity = nil
            }
            var dirty: Activity = .unknown
            if spec.backend == .rclone, let endpoint, failure == .none {
                dirty = (try? await RcloneStatus.sample(endpoint).activity) ?? .unknown
            }
            let after = try await NativeInventory().capture().mounts.filter { $0.mountPoint == spec.mountPoint }
            guard after == [mount] else { return Observation(presence: .unknown, failure: .identityMismatch) }
            return result(mount, probe, failure, dirty: dirty, image: identity,
                          backing: spec.expectedSource, capacity: capacity, normalizedSource: observedSource)
        } catch {
            return Observation(presence: .unknown, failure: LocalPath.failure(error))
        }
    }

    static func absent(_ spec: MountSpec, inventory: InventorySnapshot) throws -> Observation {
        let enclosing = inventory.mounts.filter {
            $0.mountPoint == "/" || spec.mountPoint.hasPrefix($0.mountPoint + "/")
        }.max { $0.mountPoint.count < $1.mountPoint.count }
        guard let enclosing, enclosing.isLocal,
              ["apfs", "hfs"].contains(enclosing.filesystem) else { return Observation(presence: .unknown) }
        do {
            let fd = try LocalPath.openDirectory(spec.mountPoint)
            defer { close(fd) }
            let id = try LocalPath.filesystemID(fd)
            guard inventory.mounts.contains(where: {
                $0.filesystemID == id && $0.isLocal && ["apfs", "hfs"].contains($0.filesystem)
            }),
                  LocalPath.ownedDirectory(fd) else { return Observation(presence: .unreadable) }
            return try Observation(presence: LocalPath.isEmpty(fd) ? .absent : .occupied)
        } catch {
            return Observation(presence: .unreadable, failure: LocalPath.failure(error))
        }
    }

    private static func result(_ mount: NativeMount, _ probe: Probe, _ failure: FailureKind,
                               dirty: Activity = .unknown, image: DiskIdentity? = nil, backing: String? = nil,
                               capacity: VolumeCapacity? = nil, normalizedSource: String? = nil) -> Observation {
        Observation(presence: .mounted, filesystem: mount.filesystem, source: normalizedSource ?? mount.source,
                    uuid: image?.uuid, verifiedImageIdentity: image == nil ? nil : backing,
                    probe: probe, dirtyWrites: dirty, failure: failure, filesystemID: mount.filesystemID,
                    backendVersion: image?.backend, capacity: capacity)
    }
}
