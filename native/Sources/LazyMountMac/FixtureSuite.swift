import Foundation
import Darwin
import LazyMountCore

public struct FixtureReport: Encodable, Sendable {
    public struct Step: Encodable, Sendable {
        let operation: String
        let elapsedSeconds: Double
        let backend: String?
        let files: [FileCheck]?
        let result: String
    }
    public let passed: Bool
    let suite: String
    let os: String
    let steps: [Step]
    let cleanup: String
    let failure: String?
}

/// The CLI can only create and use its own temporary images and mountpoints.
public enum FixtureSuite {
    public static func run(smbPort: UInt16? = nil, smbProof: UUID? = nil, smbPassword: String? = nil,
                           smbFaultCopy: Bool = false,
                           process: WorkerProcess = WorkerProcess()) async -> FixtureReport {
        let suite = FixtureRun(process: process, port: smbPort, proof: smbProof, password: smbPassword,
                               smbFaultCopy: smbFaultCopy)
        return await suite.run()
    }
}

private actor FixtureRun {
    let process: WorkerProcess
    let port: UInt16?
    let proof: UUID?
    let password: String?
    let smbFaultCopy: Bool
    let token = UUID()
    var steps = [FixtureReport.Step]()
    var root: URL?

    init(process: WorkerProcess, port: UInt16?, proof: UUID?, password: String?, smbFaultCopy: Bool) {
        self.process = process
        self.port = port
        self.proof = proof
        self.password = password
        self.smbFaultCopy = smbFaultCopy
    }

    func run() async -> FixtureReport {
        var failure: String?
        var cleanup = "not-created"
        do {
            try prepare()
            if port == nil { try await apfs() }
            else { try await smb() }
        } catch {
            failure = (error as? FixtureError)?.rawValue ?? String(describing: type(of: error))
        }
        if let root {
            // Retain every uncertain attachment or in-flight journal for review.
            let inventory = try? await NativeInventory().capture()
            let hasMount = inventory?.mounts.contains { $0.mountPoint.hasPrefix(root.path + "/") }
            let pending = FileManager.default.fileExists(atPath: root.appendingPathComponent("operation.pending").path)
            let attached = try? DiskImages.attached(root.appendingPathComponent("fixture.sparsebundle").path) == nil
            if hasMount == false, !pending, attached == true {
                do { try FileManager.default.removeItem(at: root); cleanup = "removed" }
                catch { cleanup = "retained" }
            } else {
                cleanup = "retained"
            }
            if cleanup == "retained" { FileHandle.standardError.write(Data("Fixture retained at \(root.path)\n".utf8)) }
        }
        return FixtureReport(passed: failure == nil && cleanup == "removed",
                             suite: port == nil ? "local-apfs" : "loopback-smb",
                             os: ProcessInfo.processInfo.operatingSystemVersionString,
                             steps: steps, cleanup: cleanup, failure: failure)
    }

    private func prepare() throws {
        var template = Array("/private/tmp/lazymount-fixture.XXXXXX".utf8CString)
        let path = template.withUnsafeMutableBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        guard let path else { throw LocalPath.error() }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        self.root = root
        try Data(token.uuidString.utf8).write(to: root.appendingPathComponent("fixture-token"), options: .withoutOverwriting)
        if port != nil {
            guard let proof else { throw FixtureError.targetUnsafe }
            let fd = try PrivateFiles.directory(root, create: false)
            defer { close(fd) }
            try PrivateFiles.write(Data(proof.uuidString.utf8), name: "smb-proof", in: fd, replace: false)
        }
        for directory in ["apfs", "smb"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory),
                                                     withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }

    @discardableResult
    private func command(_ action: FixtureAction, expectedError: String? = nil, allowTransportFailure: Bool = false,
                         expectedID: FilesystemID? = nil,
                         timeoutAction: (@Sendable () async -> Void)? = nil) async throws -> FixtureResult {
        guard let root else { throw FixtureError.invalidRoot }
        let request = IORequest.fixture(FixtureRequest(root: root.path, token: token, action: action, port: port,
                                                     smbPassword: action == .smbMount ? password : nil,
                                                     expectedFilesystemID: expectedID))
        var timedOut = false
        for await event in process.run(request, timeout: .seconds(30), reply: IOReply.self) {
            switch event {
            case .timedOut:
                timedOut = true
                await timeoutAction?()
            case .exited(let result):
                guard let response = try result.get().fixture else { throw FixtureError.malformedResult }
                steps.append(.init(operation: action.rawValue, elapsedSeconds: response.elapsedSeconds,
                                   backend: response.backend, files: response.files,
                                   result: timedOut ? "timeout; worker eventually exited" : response.error ?? "passed"))
                let transientFailure = allowTransportFailure && response.error.map {
                    [EIO, ENETDOWN, ENETUNREACH, ECONNRESET, ETIMEDOUT, ENOTCONN, ESTALE]
                        .contains(Int32($0.replacingOccurrences(of: "posix-", with: "")) ?? 0)
                } == true
                guard (response.error == expectedError || transientFailure), !timedOut
                else { throw FixtureError.malformedResult }
                return response
            }
        }
        throw FixtureError.malformedResult
    }

    private func apfs() async throws {
        try await command(.create)
        guard let root, let pin = UUID(uuidString: try String(
            contentsOf: root.appendingPathComponent("volume-uuid"), encoding: .utf8)) else {
            throw FixtureError.identityMismatch
        }
        let id = MountID("fixture")
        let spec = MountSpec(id: id, backend: .apfsImage, mountPoint: root.appendingPathComponent("apfs").path,
                             expectedSource: root.appendingPathComponent("fixture.sparsebundle").path, expectedUUID: pin)
        let coordinator = MountCoordinator(topology: try Topology([spec]))
        let operations = MountOperations(coordinator: coordinator, backend: APFSBackend(suite: self))
        _ = try await operations.perform(.mount, on: id)
        let written = try await command(.write).files
        try await command(.mixed)
        try await command(.permission)
        try await command(.capacity)

        let busy = try FileHandle(forReadingFrom: URL(fileURLWithPath: spec.mountPoint)
            .appendingPathComponent("fixture-4096.bin"))
        do { try await command(.eject, expectedError: FixtureError.busy.rawValue) }
        catch { try? busy.close(); throw error }
        try busy.close()

        _ = try await operations.perform(.normalUnmount, on: id)
        _ = try await operations.perform(.mount, on: id)
        guard let written, try await command(.readback).files == written else { throw FixtureError.dataMismatch }
        _ = try await operations.perform(.normalUnmount, on: id)
    }

    private struct APFSBackend: MountOperationBackend {
        let suite: FixtureRun

        func observe(_ id: MountID) async throws -> Observation {
            guard let observed = try await suite.command(.inspect).observation else {
                throw FixtureError.identityMismatch
            }
            return observed
        }

        func execute(_ lease: OperationLease, expected: Observation) -> AsyncStream<MutationProgress> {
            AsyncStream { stream in
                Task {
                    do {
                        let action: FixtureAction
                        switch lease.mutation {
                        case .mount: action = .mount
                        case .normalUnmount: action = .eject
                        case .normalRemount: throw FixtureError.targetUnsafe
                        }
                        try await suite.command(action, expectedID: expected.filesystemID) {
                            stream.yield(.timedOut)
                        }
                        stream.yield(.exited(.success(())))
                    } catch { stream.yield(.exited(.failure(error))) }
                    stream.finish()
                }
            }
        }
    }

    private func smb() async throws {
        try await command(.smbMount)
        let written: [FileCheck]?
        var copy: [FileCheck]?
        var copyReadback: FixtureAction = .smbCopyReadback
        do {
            written = try await command(.smbProbe).files
            if smbFaultCopy { copy = try await command(.smbCopy, allowTransportFailure: true).files }
        }
        catch {
            _ = try? await command(.smbUnmount)
            throw error
        }
        try await command(.smbUnmount)
        try await command(.smbMount)
        let read: [FileCheck]?
        do {
            read = try await command(.smbReadback).files
            if smbFaultCopy {
                if copy == nil {
                    copy = try await command(.smbRetry).files
                    copyReadback = .smbRetryReadback
                }
                guard let copy, try await command(copyReadback).files == copy else {
                    throw FixtureError.dataMismatch
                }
            }
        }
        catch {
            _ = try? await command(.smbUnmount)
            throw error
        }
        try await command(.smbUnmount)
        guard let written, written == read else { throw FixtureError.dataMismatch }
    }
}
