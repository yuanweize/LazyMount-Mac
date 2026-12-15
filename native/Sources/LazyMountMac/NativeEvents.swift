import Foundation
import DiskArbitration
import CoreFoundation
import Network
import AppKit

public enum NativeEvent: String, Hashable, Sendable {
    case diskChanged, wake, networkChanged, reconcile, manual, retryProbe
}

private final class EventSink: Sendable {
    let continuation: AsyncStream<NativeEvent>.Continuation
    init(_ continuation: AsyncStream<NativeEvent>.Continuation) { self.continuation = continuation }
    func diskChanged() { continuation.yield(.diskChanged) }
}
private let diskCallback: DADiskAppearedCallback = { _, context in
    if let context { Unmanaged<EventSink>.fromOpaque(context).takeUnretainedValue().diskChanged() }
}
private let descriptionCallback: DADiskDescriptionChangedCallback = { _, _, context in
    if let context { Unmanaged<EventSink>.fromOpaque(context).takeUnretainedValue().diskChanged() }
}

// All DA registration/lifetime changes happen on the main run loop. Events
// carry no DADisk references across concurrency domains.
@MainActor
public final class NativeEvents {
    public let events: AsyncStream<NativeEvent>
    private let sink: EventSink
    private var session: DASession?
    private var monitor: NWPathMonitor?
    private var observers: [NSObjectProtocol] = []
    private var timer: Task<Void, Never>?
    private var started = false
    private var finished = false
    public init() {
        let pair = AsyncStream<NativeEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
        events = pair.stream
        sink = EventSink(pair.continuation)
    }
    public func start() {
        guard !started, !finished else { return }; started = true
        if let s = DASessionCreate(kCFAllocatorDefault) {
            session = s
            let context = Unmanaged.passUnretained(sink).toOpaque()
            DARegisterDiskAppearedCallback(s, nil, diskCallback, context)
            DARegisterDiskDisappearedCallback(s, nil, diskCallback, context)
            DARegisterDiskDescriptionChangedCallback(s, nil, nil, descriptionCallback, context)
            DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        let m = NWPathMonitor()
        let sink = self.sink
        m.pathUpdateHandler = { _ in sink.continuation.yield(.networkChanged) }
        m.start(queue: DispatchQueue(label: "org.lazymount.native.network"))
        monitor = m
        let center = NSWorkspace.shared.notificationCenter
        for (name, event) in [(NSWorkspace.didWakeNotification, NativeEvent.wake),
                              (NSWorkspace.didMountNotification, .diskChanged),
                              (NSWorkspace.didUnmountNotification, .diskChanged)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                sink.continuation.yield(event)
            })
        }
        timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                sink.continuation.yield(.reconcile)
            }
        }
        sink.continuation.yield(.reconcile)
    }
    // Single-use lifecycle. Call on the main actor before discarding.
    public func stop() {
        guard started else { return }; started = false; finished = true
        if let s = session {
            DASessionUnscheduleFromRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        session = nil
        monitor?.cancel(); monitor = nil
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        timer?.cancel(); timer = nil
        sink.continuation.finish()
    }
}
