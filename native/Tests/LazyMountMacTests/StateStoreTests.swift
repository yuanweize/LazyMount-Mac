import XCTest
@testable import LazyMountMac

@MainActor
final class StateStoreTests: XCTestCase {
    func testCorruptionIsQuarantinedAndOnlyOneWriterCanOpen() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fd = try PrivateFiles.directory(root, create: false)
        defer { close(fd) }
        try PrivateFiles.write(Data("broken".utf8), name: "shadow.json", in: fd, replace: false)
        let store = try NativeStateStore(url: root)
        XCTAssertThrowsError(try NativeStateStore(url: root))
        let restored = try await store.recover()
        XCTAssertNil(restored)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix("shadow-corrupt-") })
    }

    func testNewerStateSchemaIsPreserved() async throws {
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let store = try NativeStateStore(url: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let fd = try PrivateFiles.directory(root, create: false)
        defer { close(fd) }
        let data = Data(#"{"schemaVersion":2}"#.utf8)
        try PrivateFiles.write(data, name: "shadow.json", in: fd, replace: false)
        do {
            _ = try await store.recover()
            XCTFail("Unexpected decode")
        } catch { XCTAssertEqual(error as? SettingsError, .invalidSchema) }
        XCTAssertEqual(try PrivateFiles.read("shadow.json", from: fd), data)
    }
}
