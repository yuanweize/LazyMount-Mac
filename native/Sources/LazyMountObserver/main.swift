import Foundation
import LazyMountMac

if Array(CommandLine.arguments.dropFirst()) == ["--validate-configuration"] {
    do {
        let data = try FileHandle.standardInput.read(upToCount: 256 * 1024 + 1) ?? Data()
        guard data.count <= 256 * 1024 else { exit(65) }
        let configuration = try JSONDecoder().decode(NativeConfiguration.self, from: data)
        try configuration.requireOperational()
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Operational configuration rejected.\n".utf8))
        exit(65)
    }
}

if Array(CommandLine.arguments.dropFirst()) == ["--verify-existing-credentials"] {
    do {
        let counts = try await CredentialAvailability.existingSMB()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(counts), as: UTF8.self))
        exit(counts["accessible", default: 0] == counts.values.reduce(0, +) ? 0 : 1)
    } catch { exit(1) }
}

if Array(CommandLine.arguments.dropFirst()) == ["--verify-fresh-smb-session"] {
    do {
        let counts = try await CredentialAvailability.freshReadOnlySMB()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(counts), as: UTF8.self))
        let verified = counts["verifiedAndUnmounted", default: 0]
        exit(verified > 0 && verified == counts.values.reduce(0, +) ? 0 : 1)
    } catch { exit(1) }
}

if CommandLine.arguments.dropFirst().first == "--validate-mounted" {
    let args = Array(CommandLine.arguments.dropFirst())
    let compact = args.count == 3 && args.last == "--compact"
    guard args.count == 2 || compact, ["smb", "apfs"].contains(args[1]) else { exit(64) }
    let report: LiveValidationReport
    do {
        report = try await LiveValidation.run(target: args[1], configuration: NativeConfiguration.load(), compact: compact)
    } catch {
        FileHandle.standardError.write(Data("Validation could not obtain a verified worker report.\n".utf8))
        exit(1)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
    exit(report.passed ? 0 : 1)
}

if CommandLine.arguments.dropFirst().first == "--shadow" {
    let options = Array(CommandLine.arguments.dropFirst())
    guard options == ["--shadow"] || options == ["--shadow", "--compare-legacy"] else { exit(64) }
    let config = try NativeConfiguration.load()
    let engine = try ShadowEngine(configuration: config)
    await engine.requestRefresh()
    for await snapshot in engine.updates where !snapshot.refreshing {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let legacy = options.count == 2 ? LegacySummary.capture() : nil
        print(String(decoding: try encoder.encode(ShadowComparison(native: snapshot.report, legacy: legacy)),
                     as: UTF8.self))
        break
    }
    exit(0)
}

// Redacted read-only CLI. No mutation executor is linked.
struct Report: Encodable {
    let source: String
    let mountTypes: [String: Int]
    let observations: Int
    let note: String
}
struct ShadowComparison: Encodable {
    let native: EngineReport
    let legacy: [String: Int]?
}
if ["--fixture-apfs", "--fixture-smb", "--fixture-smb-fault"].contains(
    CommandLine.arguments.dropFirst().first ?? "") {
    let args = Array(CommandLine.arguments.dropFirst())
    let port: UInt16?
    let proof: UUID?
    let password: String?
    if args == ["--fixture-apfs"] { port = nil; proof = nil; password = nil }
    else if args.count == 2, let value = UInt16(args[1]), value > 1024,
            let line = readLine(), let token = UUID(uuidString: line),
            let secret = readLine(), UUID(uuidString: secret) != nil {
        port = value
        proof = token
        password = secret
    } else { exit(64) }
    let report = await FixtureSuite.run(smbPort: port, smbProof: proof, smbPassword: password,
                                        smbFaultCopy: args.first == "--fixture-smb-fault")
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(report), as: UTF8.self))
    exit(report.passed ? 0 : 1)
}
if CommandLine.arguments.contains("--events") {
    let events = await MainActor.run {
        let source = NativeEvents()
        source.start()
        return source
    }
    let consumer = Task {
        var counts: [String: Int] = [:]
        for await event in events.events {
            counts[String(describing: event), default: 0] += 1
        }
        return counts
    }
    try await Task.sleep(for: .seconds(2))
    await MainActor.run { events.stop() }
    let counts = await consumer.value
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(counts), as: UTF8.self))
    exit(0)
}
let inventory = try await NativeInventory().capture()
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
print(String(decoding: try encoder.encode(Report(source: "getmntinfo(MNT_NOWAIT)",
    mountTypes: inventory.counts, observations: inventory.mounts.count,
    note: "Read-only cached inventory. Presence does not prove health or write durability.")), as: UTF8.self))
