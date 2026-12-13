import Foundation
import Darwin
import LazyMountCore

public struct NativeMount: Sendable, Identifiable, Equatable {
    public let mountPoint: String
    public let filesystem: String
    public let source: String
    public let filesystemID: FilesystemID
    public let isLocal: Bool
    public let isReadOnly: Bool
    public var id: String { mountPoint }
    public var displayName: String {
        mountPoint == "/" ? "Startup volume" : (mountPoint as NSString).lastPathComponent
    }
    public var isRelevantStorage: Bool {
        ["smbfs", "nfs", "apfs", "macfuse", "fuse", "fusefs", "osxfuse"].contains(filesystem)
    }
}
public struct InventorySnapshot: Sendable {
    public let capturedAt: Date
    public let mounts: [NativeMount]
    public var counts: [String: Int] {
        Dictionary(grouping: mounts, by: \.filesystem).mapValues(\.count)
    }
}
public enum InventoryError: Error { case unavailable }

// Serializes copying the static getmntinfo buffer. Does not refresh remote
// filesystem statistics or inspect mountpoint contents.
public actor NativeInventory {
    private static let bufferLock = NSLock()
    public init() {}
    public func capture() throws -> InventorySnapshot {
        Self.bufferLock.lock(); defer { Self.bufferLock.unlock() }
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { throw InventoryError.unavailable }
        func string<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        let mounts = UnsafeBufferPointer(start: buffer, count: Int(count)).map {
            NativeMount(mountPoint: string($0.f_mntonname), filesystem: string($0.f_fstypename),
                        source: string($0.f_mntfromname),
                        filesystemID: FilesystemID($0.f_fsid.val.0, $0.f_fsid.val.1),
                        isLocal: $0.f_flags & UInt32(MNT_LOCAL) != 0,
                        isReadOnly: $0.f_flags & UInt32(MNT_RDONLY) != 0)
        }
        return InventorySnapshot(capturedAt: Date(), mounts: mounts)
    }
    // Cached inventory alone cannot prove absence is safe, active I/O is idle,
    // a specific APFS image backing identity, or a fresh successful probe.
    public func observe(_ spec: MountSpec, in snapshot: InventorySnapshot) -> Observation {
        let matches = snapshot.mounts.filter { $0.mountPoint == spec.mountPoint }
        guard matches.count == 1, let match = matches.first else {
            return Observation(presence: .unknown)
        }
        return Observation(presence: .mounted, filesystem: match.filesystem, source: match.source,
                           filesystemID: match.filesystemID)
    }
}
