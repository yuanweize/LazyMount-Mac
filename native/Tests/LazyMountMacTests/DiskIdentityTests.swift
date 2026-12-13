import XCTest
@testable import LazyMountMac

final class DiskIdentityTests: XCTestCase {
    let pin = UUID()
    func container(store: String = "disk6s1", id: String = "disk7") -> [String: Any] {
        ["ContainerReference": id, "PhysicalStores": [["DeviceIdentifier": store]],
         "Volumes": [["DeviceIdentifier": id + "s1", "APFSVolumeUUID": pin.uuidString]]]
    }

    func testPhysicalStoreAndPinnedUUIDAreBothRequired() throws {
        let entities: Set<String> = ["disk6", "disk6s1", "disk7", "disk7s1"]
        let result = try DiskImages.resolve(entities: entities, containers: [container()], pin: pin)
        XCTAssertEqual(result.wholeDisk, "disk6")
        XCTAssertThrowsError(try DiskImages.resolve(entities: entities, containers: [container()], pin: UUID()))
        XCTAssertThrowsError(try DiskImages.resolve(entities: entities,
                                                   containers: [container(store: "disk9s1")], pin: pin))
        XCTAssertThrowsError(try DiskImages.resolve(entities: entities,
                                                   containers: [container(), container(store: "disk9s1")], pin: pin))
    }
}
