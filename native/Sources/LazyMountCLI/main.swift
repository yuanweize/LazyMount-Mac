import Darwin
import Foundation
import LazyMountCore
import LazyMountIPC
import LazyMountMac

struct PublicStatus: Encodable {
    let mode: RuntimeMode
    let generation: UInt64
    let automaticMounting: Bool
    let totals: [String: Int]
    let inProgress: Int
    struct Check: Encodable {
        let health: Health
        let presence: Presence
        let read: Probe
        let write: Probe
        let writeBack: Probe
        let failure: FailureKind
        let pending: Activity
        let transfers: TransferSnapshot?
        let reason: String
        let recovery: RecoveryDetails
    }
    let checks: [Check]

    init(_ value: RuntimeStatus) {
        checks = value.mounts.map {
            let o = $0.observation
            return Check(health: $0.health, presence: o.presence, read: o.probe, write: o.writeProbe ?? .unknown,
                         writeBack: o.writeBack, failure: o.failure,
                         pending: o.dirtyWrites, transfers: o.transfers, reason: $0.reason,
                         recovery: value.details(for: $0.id))
        }
        mode = value.mode
        generation = value.generation
        automaticMounting = value.automaticMounting
        totals = Dictionary(grouping: value.mounts, by: { $0.health.rawValue }).mapValues(\.count)
        inProgress = value.activeOperations.count
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args == ["migration-preview"] {
    do {
        let plan = try LegacyMigration.discover(current: NativeConfiguration.load())
        struct Summary: Encodable {
            let foundEarlierConfiguration: Bool
            let importableProfiles: Int
            let profilesNeedingReview: Int
            let issues: [LegacyMigrationIssue]
            let recognizedInstallationGenerations: [Int]
            let lastImport: String?
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let lastImport = try MigrationImportJournal().reconcile().map { String(describing: $0.outcome) }
        let summary = Summary(foundEarlierConfiguration: plan.hasLegacyConfiguration, importableProfiles: plan.added.count,
                              profilesNeedingReview: plan.pending.count, issues: plan.issues,
                              recognizedInstallationGenerations: plan.installations.compactMap(\.generation),
                              lastImport: lastImport)
        print(String(decoding: try encoder.encode(summary), as: UTF8.self))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("The installed configuration could not be inspected safely.\n".utf8))
        exit(1)
    }
}
if args == ["dependencies"] || args == ["engine-capabilities"] {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let output: Data
        if args == ["dependencies"] { output = try encoder.encode(await RcloneDependencies.discover()) }
        else { output = try encoder.encode(await EngineCapabilityRegistry.inspect()) }
        print(String(decoding: output, as: UTF8.self))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Shared dependency discovery was interrupted.\n".utf8))
        exit(1)
    }
}
let request: RuntimeRequest
switch args {
case [], ["status"]: request = .status
case ["refresh"]: request = .refresh
case ["pause"]: request = .setAutomaticMounting(false)
case ["resume"]: request = .setAutomaticMounting(true)
case _ where args.count == 2 && ["mount", "retry"].contains(args[0]):
    request = .operation(MountID(args[1]), .mount)
case _ where args.count == 2 && args[0] == "unmount":
    request = .operation(MountID(args[1]), .normalUnmount)
case _ where args.count == 2 && args[0] == "reconnect":
    request = .operation(MountID(args[1]), .normalRemount)
default:
    FileHandle.standardError.write(Data("Usage: lazymountctl status|refresh|pause|resume|dependencies|engine-capabilities|migration-preview|mount ID|retry ID|unmount ID|reconnect ID\n".utf8))
    exit(64)
}

do {
    let response = try await RuntimeClient().request(request)
    if let error = response.error {
        FileHandle.standardError.write(Data(("Runtime: " + error + "\n").utf8))
        exit(1)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let status = response.status {
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(PublicStatus(status)), as: UTF8.self))
    } else {
        print(String(decoding: try encoder.encode(response), as: UTF8.self))
    }
} catch {
    FileHandle.standardError.write(Data("LazyMount runtime is unavailable or rejected the local connection.\n".utf8))
    exit(1)
}
