import Foundation
import LazyMountCore
import XCTest
@testable import LazyMountMac

@MainActor
final class WorkerLifecycleTests: XCTestCase {
    func testLateValidationPreservesEvidenceButNeverPasses() {
        let report = LiveValidationReport(target: "smb", filesystem: nil, backend: nil, availableBytes: nil,
                                          byteBudget: nil, files: [.init(bytes: 4096, sha256: "fixture", elapsedSeconds: 1)],
                                          concurrentFiles: 32, elapsedSeconds: 91, cleaned: true, error: nil)
        XCTAssertTrue(report.accountingForDeadline(false).passed)
        let late = report.accountingForDeadline(true)
        XCTAssertFalse(late.passed)
        XCTAssertTrue(late.cleaned)
        XCTAssertEqual(late.files.first?.sha256, "fixture")
        XCTAssertEqual(late.error, "operationTimedOut")
    }

    func testLiveValidationRejectsLateWriteAdmission() throws {
        let start = ContinuousClock.now
        XCTAssertNoThrow(try LiveWorkload.checkAdmission(since: start, now: start + .seconds(84)))
        for delay in [85, 90, 900] {
            XCTAssertThrowsError(try LiveWorkload.checkAdmission(since: start, now: start + .seconds(delay))) {
                guard case SafetyError.operationTimedOut = $0 else { return XCTFail("Unexpected error") }
            }
        }
    }

    func testReadDeadlineDeliversWorkerExitAfterTimeout() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let process = directory.appendingPathComponent("read-only-worker")
        try Data("#!/bin/sh\nexec /bin/sleep 120\n".utf8).write(to: process)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: process.path)
        let spec = MountSpec(id: MountID("fixture"), backend: .smb, mountPoint: "/Volumes/fixture",
                             expectedSource: "//example/fixture")
        let begin = ContinuousClock.now
        var sawDeadline = false
        var sawExit = false
        for await event in WorkerProcess(executable: process).run(.observe(spec, nil), timeout: .milliseconds(120),
                                                                   reply: IOReply.self) {
            switch event {
            case .timedOut: sawDeadline = true
            case .exited:
                XCTAssertTrue(sawDeadline)
                sawExit = true
            }
        }
        XCTAssertTrue(sawExit)
        XCTAssertLessThan(begin.duration(to: .now), .seconds(5))
    }
}
