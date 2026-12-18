import Foundation
import LazyMountCore
import LazyMountMac

// A hint only. The reader always fetches a fresh status over the private socket.
public enum RuntimeHint {
    public static var name: String { "org.lazymount.native.changed.\(getuid())" }
}

public enum RuntimeMode: String, Codable, Sendable { case observe, active }

public enum RuntimeRequest: Codable, Sendable {
    case status, configuration, refresh
    case activateFreshInstallation(expectedRevision: String)
    case operation(MountID, Mutation)
    case setAutomaticMounting(Bool)
    case commit(NativeConfiguration, expectedRevision: String)
    case importLegacy(expectedRevision: String, installations: [LegacyInstallation])
    case beginSMBCredentialVerification(MountID, revision: String, reference: CredentialReference)
    case smbCredentialVerification(UUID)
    case beginDiskImageCreation(DiskImageCreationPlan)
    case diskImageCreation(UUID)
}

public enum SMBCredentialVerification: Codable, Sendable {
    case verifying, saved, failed(String)
}
public enum DiskImageCreationState: Codable, Sendable {
    case creating, completed(DiskImageCreationReceipt), failed(String)
}

public struct RuntimeOperation: Codable, Sendable, Identifiable {
    public let id: UUID
    public let mount: MountID
    public let mutation: Mutation
    public let startedAt: Date
    public let manual: Bool?

    public init(id: UUID = UUID(), mount: MountID, mutation: Mutation, startedAt: Date = Date(), manual: Bool? = nil) {
        self.id = id
        self.mount = mount
        self.mutation = mutation
        self.startedAt = startedAt
        self.manual = manual
    }
}

public struct RuntimeActivity: Codable, Sendable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let mount: MountID?
    public let message: String
    public let automatic: Bool?
    public let cause: FailureKind?
    public let mutation: Mutation?

    public init(id: UUID = UUID(), timestamp: Date = Date(), mount: MountID?, message: String,
                automatic: Bool? = nil, cause: FailureKind? = nil, mutation: Mutation? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.mount = mount
        self.message = message
        self.automatic = automatic
        self.cause = cause
        self.mutation = mutation
    }
}

public struct RecoveryState: Codable, Sendable, Equatable {
    public let requiresAction: Bool
    public let suppressed: Bool
    public let nextRetry: Date?

    public init(schedule: RecoverySchedule?, suppressed: Bool, automatic: Bool) {
        // A cooldown permits a future attempt. Only the manual hold has no deadline.
        requiresAction = schedule?.nextRetry == nil && schedule?.permitsAttempt(at: .now) == false
        self.suppressed = suppressed
        nextRetry = automatic && !suppressed ? schedule?.nextRetry : nil
    }
}

public struct RecoveryDetails: Encodable, Sendable, Equatable {
    public let state: RecoveryState?
    public let lastConnected: Date?
    public let lastError: String?
    public let failedAt: Date?
    public let unresolvedError: String?
}

public struct RuntimeStatus: Codable, Sendable {
    public let mode: RuntimeMode
    public let mounts: [MountSnapshot]
    public let activeOperations: [RuntimeOperation]
    public let automaticMounting: Bool
    public let activity: [RuntimeActivity]
    public let generation: UInt64
    public let recovery: [String: RecoveryState]?

    /// Activity is newest first. Older runtimes have no schedule or mutation
    /// metadata. An untyped success could be an eject, never infer a connection.
    public func details(for id: MountID) -> RecoveryDetails {
        let events = activity.filter { $0.mount == id }
        let connected = events.first {
            $0.message == "operationVerified" && ($0.mutation == .mount || $0.mutation == .normalRemount)
        }
        let failure = events.first {
            !["operationAccepted", "operationVerified", "journalReconciled"].contains($0.message)
        }
        return RecoveryDetails(state: recovery?[id.rawValue], lastConnected: connected?.timestamp,
                               lastError: failure?.message, failedAt: failure?.timestamp,
                               unresolvedError: failure?.id == events.first?.id ? failure?.message : nil)
    }

    public init(mode: RuntimeMode, mounts: [MountSnapshot], activeOperations: [RuntimeOperation],
                automaticMounting: Bool, activity: [RuntimeActivity], generation: UInt64,
                recovery: [String: RecoveryState]? = nil) {
        self.mode = mode
        self.mounts = mounts
        self.activeOperations = activeOperations
        self.automaticMounting = automaticMounting
        self.activity = activity
        self.generation = generation
        self.recovery = recovery
    }
}

public struct RuntimeResponse: Codable, Sendable {
    public let status: RuntimeStatus?
    public let configuration: NativeConfiguration?
    public let revision: String?
    public let error: String?
    public let operationID: UUID?
    public let credentialVerification: SMBCredentialVerification?
    public let diskImageCreation: DiskImageCreationState?
    public let migrationReceiptPending: Bool?

    public init(status: RuntimeStatus? = nil, configuration: NativeConfiguration? = nil,
                revision: String? = nil, error: String? = nil, operationID: UUID? = nil,
                credentialVerification: SMBCredentialVerification? = nil,
                diskImageCreation: DiskImageCreationState? = nil, migrationReceiptPending: Bool? = nil) {
        self.status = status
        self.configuration = configuration
        self.revision = revision
        self.error = error
        self.operationID = operationID
        self.credentialVerification = credentialVerification
        self.diskImageCreation = diskImageCreation
        self.migrationReceiptPending = migrationReceiptPending
    }
}

struct RuntimeEnvelope: Codable, Sendable {
    let protocolVersion: Int
    let request: RuntimeRequest

    init(_ request: RuntimeRequest) {
        self.protocolVersion = 1
        self.request = request
    }
}
