import Foundation
import XCTest
@testable import LazyMountMac

final class ConnectionCheckTests: XCTestCase {
    func testRcloneOutputSeparatesNetworkLoginPathAndLockedConfiguration() {
        XCTAssertEqual(RcloneRemoteCheck.classify("Failed to create file system: dial tcp 10.0.0.1:22: i/o timeout"),
                       .networkUnreachable)
        XCTAssertEqual(RcloneRemoteCheck.classify("couldn't connect SSH: ssh: handshake failed: ssh: unable to authenticate"),
                       .authenticationFailed)
        XCTAssertEqual(RcloneRemoteCheck.classify("error listing: directory not found"), .pathNotFound)
        XCTAssertEqual(RcloneRemoteCheck.classify("Failed to load config file: unable to decrypt configuration"),
                       .configurationLocked)
        XCTAssertEqual(RcloneRemoteCheck.classify("something unexpected"), .failed)
    }

    func testRcloneCheckRefusesMissingExecutableWithoutRunning() async {
        let profile = RcloneProfile(executable: "/nonexistent/rclone", remote: "remote:path", configPath: "",
                                    cachePath: "", arguments: [], reachabilityHint: nil)
        let result = await RcloneRemoteCheck.run(profile)
        XCTAssertEqual(result, .executableUnavailable)
    }

    func testSMBLoginRefusalsCoverServersThatAnswerWithAccessDenied() {
        XCTAssertTrue(SMBAuthenticationCheck.isLoginRefusal(POSIXError(.ECONNREFUSED)))
        XCTAssertTrue(SMBAuthenticationCheck.isLoginRefusal(POSIXError(.EACCES)))
        XCTAssertTrue(SMBAuthenticationCheck.isLoginRefusal(POSIXError(.EPERM)))
        XCTAssertFalse(SMBAuthenticationCheck.isLoginRefusal(POSIXError(.ETIMEDOUT)))
        XCTAssertEqual(SMBAuthenticationCheck.classify(POSIXError(.ENOENT)), .shareNotFound)
        XCTAssertEqual(SMBAuthenticationCheck.classify(POSIXError(.EHOSTUNREACH)), .networkUnreachable)
    }

    func testUnreachableServerIsReportedBeforeAnyCredentialRead() async {
        // TEST-NET-1 is never routed; no Keychain item is consulted.
        let profile = SMBProfile(host: "192.0.2.1", port: 445, share: "share", account: "nobody", credential: nil)
        let result = await SMBAuthenticationCheck.run(profile, password: nil)
        XCTAssertEqual(result, .networkUnreachable)
    }

    func testServiceWorkerFollowsTheInstalledLaunchAgentCopy() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("lazymount-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let macOS = home.appendingPathComponent("Applications/LazyMount.app/Contents/MacOS")
        let agents = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        XCTAssertNil(WorkerProcess.installedServiceWorker(home: home))

        let worker = macOS.appendingPathComponent("lazymount-io")
        try Data("#!/bin/sh\n".utf8).write(to: worker)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: worker.path)
        let runtime = macOS.appendingPathComponent("lazymount-runtime").path
        let plist = agents.appendingPathComponent("org.lazymount.native.plist")
        func write(_ label: String, _ program: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: [
                "Label": label, "ProgramArguments": [program, "--handoff", String(repeating: "a", count: 64)]
            ], format: .xml, options: 0)
            try data.write(to: plist)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plist.path)
        }
        try write("org.lazymount.native", runtime)
        XCTAssertEqual(WorkerProcess.installedServiceWorker(home: home)?.resolvingSymlinksInPath().path,
                       worker.resolvingSymlinksInPath().path)

        try write("org.example.other", runtime)
        XCTAssertNil(WorkerProcess.installedServiceWorker(home: home))
        try write("org.lazymount.native", "/usr/bin/true")
        XCTAssertNil(WorkerProcess.installedServiceWorker(home: home))
        try write("org.lazymount.native", runtime)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: plist.path)
        XCTAssertNil(WorkerProcess.installedServiceWorker(home: home), "A writable agent file is not trusted")
    }
}
