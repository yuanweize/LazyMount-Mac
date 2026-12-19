import Foundation
import Dispatch
import Darwin

struct ToolResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

enum ToolError: Error { case truncatedOutput, unsuccessfulCommand, invalidReply }

/// Use only inside the on-demand helper or on the worker dispatch queue.
/// Keep draining the pipe after the cap so a child cannot block on output.
enum ToolProcess {
    static func run(_ executable: String, _ arguments: [String] = [],
                    input: Data? = nil, captureErrors: Bool = false,
                    inheritedLock: Int32? = nil, lifetime: ReadOnlyLifetime? = nil) throws -> ToolResult {
        let process = Process()
        let output = Pipe()
        let inputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        // The production worker has no stderr output. Use its otherwise
        // unused descriptor for the inherited cross-engine flock.
        if let inheritedLock {
            precondition(!captureErrors)
            process.standardError = FileHandle(fileDescriptor: inheritedLock, closeOnDealloc: false)
        } else {
            process.standardError = captureErrors ? errorPipe : FileHandle.nullDevice
        }
        process.standardInput = input == nil ? FileHandle.nullDevice : inputPipe
        // The helper has no reason to inherit user tool-injection or RC settings.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C",
                               "HOME": NSHomeDirectory()]
        try process.run()
        lifetime?.attach(process)
        defer { lifetime?.detach() }
        try output.fileHandleForWriting.close()
        if captureErrors { try errorPipe.fileHandleForWriting.close() }
        if let input {
            try? inputPipe.fileHandleForReading.close()
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? inputPipe.fileHandleForWriting.write(contentsOf: input)
            try? inputPipe.fileHandleForWriting.close()
        }
        let diagnostic = captureErrors ? DiagnosticOutput(handle: errorPipe.fileHandleForReading) : nil
        if let diagnostic { DispatchQueue.global(qos: .utility).async { diagnostic.read() } }
        let stdout = Result { try drain(output.fileHandleForReading) }
        process.waitUntilExit()
        return try ToolResult(status: process.terminationStatus, stdout: stdout.get(),
                              stderr: diagnostic?.data() ?? Data())
    }

    fileprivate static func drain(_ handle: FileHandle) throws -> Data {
        let limit = 8 * 1024 * 1024
        var data = Data()
        var overflow = false
        while let chunk = try handle.read(upToCount: 65536), !chunk.isEmpty {
            if data.count + chunk.count <= limit, !overflow { data.append(chunk) }
            else { overflow = true }
        }
        if overflow { throw ToolError.truncatedOutput }
        return data
    }
}

final class ReadOnlyLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var terminationRequested = false

    func attach(_ child: Process) {
        lock.withLock {
            process = child
            if terminationRequested && child.isRunning { child.terminate() }
        }
    }

    func detach() { lock.withLock { process = nil } }

    func stop() {
        lock.withLock {
            terminationRequested = true
            if let process, process.isRunning { process.terminate() }
        }
    }
}

private final class DiagnosticOutput: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var result: Data?
    private let finished = DispatchSemaphore(value: 0)

    init(handle: FileHandle) { self.handle = handle }
    func read() {
        let bytes = (try? ToolProcess.drain(handle)) ?? Data([1])
        lock.withLock { result = bytes }
        finished.signal()
    }
    func data() -> Data {
        finished.wait()
        return lock.withLock { result ?? Data([1]) }
    }
}

public enum WorkerEvent<Value: Sendable>: Sendable {
    case timedOut
    case exited(Result<Value, any Error>)
}

/// Timing out reports loss of fresh evidence. The exit event remains separate.
/// The caller may retain a coordinator reservation through that exit.
public struct WorkerProcess: Sendable {
    public let executable: URL
    public init(executable: URL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
        .standardizedFileURL.deletingLastPathComponent().appendingPathComponent("lazymount-io")) {
        self.executable = executable
    }

    /// The worker that the background service itself launches. Keychain item
    /// ACLs follow the code identity of the process that creates or approves
    /// the item, so credential checks and grants made from the UI must use the
    /// service's copy. Another installed copy (for example a second download in
    /// /Applications) would otherwise report success for the wrong identity.
    public static var service: WorkerProcess {
        if let worker = installedServiceWorker() { return WorkerProcess(executable: worker) }
        return WorkerProcess()
    }

    /// True when the UI runs from a copy other than the service's.
    public static var serviceUsesAnotherCopy: Bool {
        guard let worker = installedServiceWorker() else { return false }
        return worker.resolvingSymlinksInPath() != WorkerProcess().executable.resolvingSymlinksInPath()
    }

    static func installedServiceWorker(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let plist = home.appendingPathComponent("Library/LaunchAgents/org.lazymount.native.plist")
        var info = stat()
        guard lstat(plist.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0,
              let data = try? Data(contentsOf: plist),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              object["Label"] as? String == "org.lazymount.native",
              let runtime = (object["ProgramArguments"] as? [String])?.first,
              runtime.hasSuffix(".app/Contents/MacOS/lazymount-runtime") else { return nil }
        let worker = URL(fileURLWithPath: runtime).deletingLastPathComponent().appendingPathComponent("lazymount-io")
        guard let canonical = RcloneDependencies.canonicalExecutable(worker.path),
              canonical.hasSuffix("/Contents/MacOS/lazymount-io") else { return nil }
        var workerInfo = stat()
        guard lstat(canonical, &workerInfo) == 0, workerInfo.st_mode & 0o022 == 0,
              workerInfo.st_uid == getuid() || workerInfo.st_uid == 0 else { return nil }
        return URL(fileURLWithPath: canonical)
    }

    func run<Reply: Decodable & Sendable>(
        _ request: IORequest, timeout: Duration, reply: Reply.Type,
        authority: ProductionAuthority? = nil
    ) -> AsyncStream<WorkerEvent<Reply>> {
        AsyncStream { stream in
            let lifetime = request.cancellableObservation ? ReadOnlyLifetime() : nil
            stream.onTermination = { @Sendable reason in
                if case .cancelled = reason { lifetime?.stop() }
            }
            let timer = Task.detached {
                do { try await Task.sleep(for: timeout) } catch { return }
                stream.yield(.timedOut)
                lifetime?.stop()
            }
            DispatchQueue.global(qos: .utility).async {
                let result = Result {
                    let bytes = try JSONEncoder().encode(request)
                    // The single bounded message fits in the request pipe.
                    guard bytes.count <= 8192 else { throw ToolError.invalidReply }
                    let response = try ToolProcess.run(executable.path, input: bytes,
                                                       inheritedLock: authority?.legacyDescriptor, lifetime: lifetime)
                    guard response.status == 0 else { throw ToolError.unsuccessfulCommand }
                    return try JSONDecoder().decode(reply, from: response.stdout)
                }
                timer.cancel()
                stream.yield(.exited(result))
                stream.finish()
            }
        }
    }
}
