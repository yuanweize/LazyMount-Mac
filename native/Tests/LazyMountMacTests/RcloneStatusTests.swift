import Foundation
import XCTest
@testable import LazyMountMac

@MainActor
final class RcloneStatusTests: XCTestCase {
    func testProtectedLoopbackReportsIdleAndQueuedWrites() async throws {
        let config = ProcessInfo.processInfo.environment
        guard let value = config["LAZYMOUNT_RC_TEST_PORT"], let rcPort = UInt16(value),
              let web = config["LAZYMOUNT_RC_TEST_WEBDAV_PORT"], let webPort = UInt16(web),
              let vfs = config["LAZYMOUNT_RC_TEST_VFS"],
              let password = config["LAZYMOUNT_RC_TEST_PASSWORD"],
              vfs.hasPrefix("/private/tmp/lazymount-rc.") else {
            throw XCTSkip("Opt in with native/scripts/test-rclone-status.py")
        }
        let endpoint = RcloneEndpoint(port: rcPort, vfs: vfs, keychainAccount: "lazymount-fixture")
        let idle = try await RcloneStatus.sample(endpoint, password: password)
        XCTAssertEqual(idle.activity, .idle)
        XCTAssertEqual(idle.queued, 0)
        var upload = URLRequest(url: URL(string: "http://127.0.0.1:\(webPort)/fixture.bin")!)
        upload.httpMethod = "PUT"
        upload.httpBody = Data(repeating: 0x53, count: 4096)
        let (_, response) = try await URLSession.shared.data(for: upload)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 201)
        let queued = try await RcloneStatus.sample(endpoint, password: password)
        XCTAssertEqual(queued.activity, .active)
        XCTAssertEqual(queued.queued, 1)
    }
}
