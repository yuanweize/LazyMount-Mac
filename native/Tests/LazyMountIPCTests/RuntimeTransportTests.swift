import Darwin
import Foundation
import XCTest
@testable import LazyMountIPC

@MainActor
final class RuntimeTransportTests: XCTestCase {
    private func socketDirectory() throws -> URL {
        var template = Array("/private/tmp/lm-ipc.XXXXXX".utf8CString)
        let path = template.withUnsafeMutableBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
        return try URL(fileURLWithPath: XCTUnwrap(path), isDirectory: true)
    }

    func testOwnedPeerRoundTripAndExclusiveListener() async throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let status = RuntimeStatus(mode: .observe, mounts: [], activeOperations: [], automaticMounting: true,
                                   activity: [], generation: 7)
        let server = try RuntimeServer(directory: directory) { _ in RuntimeResponse(status: status) }
        defer { server.stop() }
        XCTAssertThrowsError(try RuntimeServer(directory: directory) { _ in RuntimeResponse() }) {
            XCTAssertEqual($0 as? RuntimeIPCError, .alreadyRunning)
        }
        let response = try await RuntimeClient(directory: directory).request(.status)
        XCTAssertEqual(response.status?.generation, 7)
        XCTAssertEqual(response.status?.mode, .observe)
        var info = stat()
        XCTAssertEqual(lstat(directory.appendingPathComponent("runtime.sock").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testRejectsPermissiveDirectoryAndSymlink() throws {
        let directory = try socketDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertThrowsError(try RuntimeServer(directory: directory) { _ in RuntimeResponse() }) {
            XCTAssertEqual($0 as? RuntimeIPCError, .insecureDirectory)
        }
        XCTAssertEqual(chmod(directory.path, 0o700), 0)
        let link = directory.appendingPathComponent("directory-symlink")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        XCTAssertThrowsError(try RuntimeServer(directory: link) { _ in RuntimeResponse() })
    }

    func testOversizedFrameRejectedBeforeBodyRead() throws {
        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        defer { sockets.forEach { close($0) } }
        var size = UInt32(UnixSocket.maxFrame + 1).bigEndian
        XCTAssertEqual(withUnsafeBytes(of: &size) { Darwin.send(sockets[0], $0.baseAddress, 4, 0) }, 4)
        XCTAssertThrowsError(try UnixSocket.receive(RuntimeEnvelope.self, fd: sockets[1])) {
            XCTAssertEqual($0 as? RuntimeIPCError, .frameTooLarge)
        }
    }
}
