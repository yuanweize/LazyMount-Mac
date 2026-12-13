import Foundation

public enum StorageCapability: String, Codable, CaseIterable, Sendable {
    case read, write, randomWrite, atomicRename, fileLocking, sync, fullSync, posixPermissions
    case extendedAttributes, sparseFiles, caseSensitivity, pendingWrites, mount, unmount, apfsBacking
    case reconnect, offlineCache
}

public enum CapabilityStatus: String, Codable, Sendable {
    case unsupported, conditional, integrated, verified
}

/// Describes the adapter and existing verification evidence. Filesystem
/// observations and per-volume identity remain separate from this matrix.
public extension StorageEngine {
    var capabilities: [StorageCapability: CapabilityStatus] {
        var matrix = Dictionary(uniqueKeysWithValues: StorageCapability.allCases.map { ($0, CapabilityStatus.unsupported) })
        func apply(_ value: CapabilityStatus, _ fields: [StorageCapability]) {
            for field in fields { matrix[field] = value }
        }
        switch self {
        case .netFS:
            apply(.verified, [.read, .write, .atomicRename, .sync, .mount, .unmount])
            apply(.conditional, [.randomWrite, .fileLocking, .fullSync, .caseSensitivity,
                                 .posixPermissions, .extendedAttributes, .sparseFiles, .apfsBacking])
            apply(.integrated, [.reconnect])
        case .diskImages2:
            apply(.verified, [.read, .write, .atomicRename, .sync, .mount, .unmount])
            apply(.conditional, [.randomWrite, .fileLocking, .fullSync, .caseSensitivity,
                                 .posixPermissions, .extendedAttributes, .sparseFiles])
            apply(.integrated, [.reconnect])
        case .rcloneFUSE, .rcloneNFS:
            apply(.integrated, [.mount, .unmount, .reconnect])
            apply(.verified, [.pendingWrites])
            apply(.conditional, [.read, .write, .randomWrite, .sync, .fileLocking, .atomicRename,
                                 .caseSensitivity, .posixPermissions, .offlineCache])
        case .nativeNFS, .nativeWebDAV:
            break
        }
        return matrix
    }

    var hasMountAdapter: Bool {
        self != .nativeNFS && self != .nativeWebDAV
    }
}
