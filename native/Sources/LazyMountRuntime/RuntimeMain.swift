import Darwin
import Foundation
import LazyMountCore
import LazyMountIPC
import LazyMountMac

@main
struct RuntimeMain {
    @MainActor static func main() async {
        umask(0o077)
        guard geteuid() != 0 else { exit(77) }

        let args = Array(CommandLine.arguments.dropFirst())
        let mode: RuntimeMode
        var handoff: String?
        let directory: URL
        switch args {
        case [] , ["--observe"]:
            mode = .observe
            directory = NativeConfiguration.directory
        case _ where args.count == 2 && args[0] == "--handoff" && args[1].count == 64 &&
                args[1].allSatisfy({ $0.isHexDigit }):
            mode = .active
            handoff = args[1]
            directory = NativeConfiguration.directory
        case ["--active"]:
            mode = .active
            directory = NativeConfiguration.directory
        case _ where args.count == 3 && args[0] == "--observe" && args[1] == "--state-directory" &&
            URL(fileURLWithPath: args[2]).deletingLastPathComponent().path == "/private/tmp" &&
            URL(fileURLWithPath: args[2]).lastPathComponent.hasPrefix("lazymount-runtime-test."):
            mode = .observe
            directory = URL(fileURLWithPath: args[2], isDirectory: true)
        default:
            FileHandle.standardError.write(Data("Usage: lazymount-runtime [--observe|--active|--handoff REVISION]\n".utf8))
            exit(64)
        }

        do {
            try NativeConfigurationStore(directory: directory).prepareStateDirectory()
            let shutdown = ShutdownSignals()
            let provider: StorageRuntime.AuthorityProvider?
            if handoff != nil {
                provider = { try FreshInstallationAuthority.acquireAfterRetirement() }
            } else if !args.contains("--observe"), directory == NativeConfiguration.directory {
                provider = { try FreshInstallationAuthority.acquire() }
            } else {
                // An explicit observation launch can never obtain production authority.
                provider = nil
            }
            let runtime = try StorageRuntime(directory: directory, authorityProvider: provider, handoff: handoff)
            let server = try RuntimeServer(directory: directory) { request in await runtime.request(request) }
            let events = NativeEvents()
            events.start()
            let eventsTask = Task {
                for await event in events.events { await runtime.signal(event) }
            }
            await runtime.start(requestedActive: mode == .active)
            for await _ in shutdown.requested {}
            eventsTask.cancel()
            events.stop()
            await runtime.shutdown()
            server.stop()
            shutdown.cancel()
        } catch {
            // Underlying paths, endpoint information, and command output are private.
            FileHandle.standardError.write(Data(
                "LazyMount runtime could not open its configuration, socket, journal, or writer lock.\n".utf8))
            exit(1)
        }
    }

    private struct ShutdownSignals {
        let requested: AsyncStream<Void>
        let sources: [any DispatchSourceSignal]

        init() {
        // launchd sends SIGTERM. Stop accepting mutations and allow an issued
        // worker to reach its definitive exit before releasing the writer lock.
            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let stream = AsyncStream<Void>.makeStream()
            requested = stream.stream
            sources = [SIGTERM, SIGINT].map {
                DispatchSource.makeSignalSource(signal: $0, queue: .global(qos: .utility))
            }
            for source in sources {
                source.setEventHandler { stream.continuation.yield(); stream.continuation.finish() }
                source.activate()
            }
        }

        func cancel() { sources.forEach { $0.cancel() } }
    }
}
