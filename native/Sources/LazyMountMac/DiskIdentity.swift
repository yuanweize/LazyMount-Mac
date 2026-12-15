import Foundation
import Darwin
import DiskArbitration
import LazyMountCore

enum DiskIdentityError: Error { case missing, ambiguous, mismatch, unavailable }

public struct AttachedImageIdentity: Codable, Sendable {
    public let uuid: UUID
    public let backend: String
}

public extension WorkerProcess {
    /// Only identifies an already attached image. No offline attachment is
    /// performed to populate a connection editor.
    func inspectAttachedImage(at path: String) async throws -> AttachedImageIdentity? {
        for await event in run(.attachedDiskImage(path), timeout: .seconds(8), reply: IOReply.self) {
            switch event {
            case .timedOut: throw POSIXError(.ETIMEDOUT)
            case .exited(let result): return try result.get().attachedImage
            }
        }
        throw CancellationError()
    }
}

struct DiskIdentity: Equatable, Sendable {
    let volume: String
    let uuid: UUID
    let container: String
    let wholeDisk: String
    let stores: Set<String>
    let backend: String
    let mountPoint: String?
}

enum DiskImages {
    static let diskutil = "/usr/sbin/diskutil"
    static let hdiutil = "/usr/bin/hdiutil"

    static func plist(_ path: String, _ args: [String], inheritedLock: Int32? = nil) throws -> [String: Any] {
        let result = try ToolProcess.run(path, args, inheritedLock: inheritedLock)
        guard result.status == 0 else { throw ToolError.unsuccessfulCommand }
        guard let result = try PropertyListSerialization.propertyList(from: result.stdout, format: nil)
            as? [String: Any] else { throw ToolError.invalidReply }
        return result
    }

    static func diskName(_ value: String) -> String? {
        let name = value.hasPrefix("/dev/") ? String(value.dropFirst(5)) : value
        return name.range(of: #"^disk[0-9]+(?:s[0-9]+)*$"#, options: .regularExpression) == nil ? nil : name
    }

    static func attached(_ path: String) throws -> [String: Any]? {
        guard let images = try plist(hdiutil, ["info", "-plist"])["images"] as? [[String: Any]] else {
            throw DiskIdentityError.unavailable
        }
        // Don't resolve every reported path: some may be on disconnected servers.
        let matches = images.filter { $0["image-path"] as? String == path }
        guard matches.count <= 1 else { throw DiskIdentityError.ambiguous }
        return matches.first
    }

    static func identity(path: String, pin: UUID?) throws -> DiskIdentity? {
        guard let image = try attached(path) else { return nil }
        guard image["owner-uid"] as? UInt32 == getuid(),
              let entries = image["system-entities"] as? [[String: Any]],
              let containers = try plist(diskutil, ["apfs", "list", "-plist"])["Containers"] as? [[String: Any]]
        else { throw DiskIdentityError.mismatch }
        let entities = Set(entries.compactMap { ($0["dev-entry"] as? String).flatMap(diskName) })
        let mapping = try resolve(entities: entities, containers: containers, pin: pin)
        let info = try plist(diskutil, ["info", "-plist", mapping.wholeDisk])
        guard info["WholeDisk"] as? Bool == true,
              info["VirtualOrPhysical"] as? String == "Virtual",
              info["DeviceIdentifier"] as? String == mapping.wholeDisk else { throw DiskIdentityError.mismatch }
        let description = try volumeDescription(mapping.volume)
        guard description.uuid == mapping.uuid else { throw DiskIdentityError.mismatch }
        return DiskIdentity(volume: mapping.volume, uuid: mapping.uuid, container: mapping.container,
                            wholeDisk: mapping.wholeDisk, stores: mapping.stores,
                            backend: image["diskimages2"] as? Bool == true ? "DiskImages2" : "DiskImages",
                            mountPoint: description.path)
    }

    struct Mapping: Equatable {
        let volume: String
        let uuid: UUID
        let container: String
        let wholeDisk: String
        let stores: Set<String>
    }

    static func resolve(entities: Set<String>, containers: [[String: Any]], pin: UUID?) throws -> Mapping {
        var matches: [Mapping] = []
        var uuidCount = 0
        var relatedContainers = 0
        for container in containers {
            guard let storeRows = container["PhysicalStores"] as? [[String: Any]],
                  let volumeRows = container["Volumes"] as? [[String: Any]] else {
                throw DiskIdentityError.unavailable
            }
            let stores = Set(storeRows.compactMap { ($0["DeviceIdentifier"] as? String).flatMap(diskName) })
            if let pin {
                uuidCount += volumeRows.filter { ($0["APFSVolumeUUID"] as? String).flatMap(UUID.init(uuidString:)) == pin }.count
            }
            guard !stores.isDisjoint(with: entities) else { continue }
            relatedContainers += 1
            guard stores.count == storeRows.count, stores.isSubset(of: entities),
                  volumeRows.count == 1, let row = volumeRows.first,
                  let containerID = (container["ContainerReference"] as? String).flatMap(diskName),
                  let device = (row["DeviceIdentifier"] as? String).flatMap(diskName),
                  let uuid = (row["APFSVolumeUUID"] as? String).flatMap(UUID.init(uuidString:)),
                  pin == nil || pin == uuid else { throw DiskIdentityError.mismatch }
            let parents = Set(stores.compactMap { store in
                store.range(of: #"^disk[0-9]+"#, options: .regularExpression).map { String(store[$0]) }
            })
            guard parents.count == 1, let whole = parents.first, entities.contains(whole), whole != containerID
            else { throw DiskIdentityError.ambiguous }
            matches.append(Mapping(volume: device, uuid: uuid, container: containerID, wholeDisk: whole, stores: stores))
        }
        guard relatedContainers == 1, matches.count == 1, pin == nil || uuidCount == 1 else {
            throw DiskIdentityError.ambiguous
        }
        return matches[0]
    }

    static func volumeDescription(_ bsd: String) throws -> (uuid: UUID, path: String?) {
        guard diskName(bsd) == bsd, let session = DASessionCreate(kCFAllocatorDefault),
              let disk = bsd.withCString({ DADiskCreateFromBSDName(kCFAllocatorDefault, session, $0) }),
              let description = DADiskCopyDescription(disk) as? [String: Any],
              let raw = description[kDADiskDescriptionVolumeUUIDKey as String],
              CFGetTypeID(raw as CFTypeRef) == CFUUIDGetTypeID(),
              description[kDADiskDescriptionVolumeKindKey as String] as? String == "apfs"
        else { throw DiskIdentityError.mismatch }
        let value = unsafeDowncast(raw as CFTypeRef, to: CFUUID.self)
        guard let text = CFUUIDCreateString(kCFAllocatorDefault, value),
              let uuid = UUID(uuidString: text as String) else { throw DiskIdentityError.mismatch }
        return (uuid, (description[kDADiskDescriptionVolumePathKey as String] as? URL)?.path)
    }

    static func attachOffline(_ path: String, readOnly: Bool = false, inheritedLock: Int32? = nil) throws {
        let modern = try ToolProcess.run(diskutil, ["image", "attach", "--help"])
        let help = String(decoding: modern.stdout, as: UTF8.self)
        guard modern.status == 0, help.contains("--noMount"), help.contains("--plist")
        else { throw DiskIdentityError.unavailable }
        _ = try plist(diskutil, ["image", "attach", "--plist", "--noMount"] + (readOnly ? ["--readOnly"] : []) + [path], inheritedLock: inheritedLock)
    }

    static func check(_ args: [String], inheritedLock: Int32? = nil) throws {
        guard try ToolProcess.run(diskutil, args, inheritedLock: inheritedLock).status == 0 else { throw ToolError.unsuccessfulCommand }
    }
}
