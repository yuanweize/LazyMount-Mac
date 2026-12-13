import CryptoKit
import Foundation
import XCTest
@testable import LazyMountMenu

@MainActor
final class BenchmarkTests: XCTestCase {
    func testReadIsBoundedAndReportsExactPrefix() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let block = Data(repeating: 0xA7, count: 2 * 1024 * 1024)
        try block.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        var hash = SHA256()
        for _ in 0..<32 {
            try handle.write(contentsOf: block)
            hash.update(data: block)
        }
        try handle.write(contentsOf: Data([0xFF]))
        try handle.close()
        var updates = 0
        let result = try await ReadBenchmark.readFile(url) { bytes, limit, rate in
            updates += 1
            XCTAssertEqual(limit, 64 * 1024 * 1024)
            XCTAssertEqual(bytes, updates * block.count)
            XCTAssertGreaterThan(rate, 0)
        }
        XCTAssertEqual(updates, 32)
        XCTAssertEqual(result, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    func testRefusesLinkAndHandlesShortFinalBlock() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = url.appendingPathExtension("link")
        try Data("abc".utf8).write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        defer { try? FileManager.default.removeItem(at: link) }
        let result = try await ReadBenchmark.readFile(url) { bytes, limit, _ in
            XCTAssertEqual(bytes, 3)
            XCTAssertEqual(limit, 3)
        }
        XCTAssertEqual(result, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        do {
            _ = try await ReadBenchmark.readFile(link) { _, _, _ in XCTFail() }
            XCTFail("Followed a symlink")
        } catch { XCTAssertEqual(error as? CocoaError, CocoaError(.fileReadNoPermission)) }
    }
}
