import Foundation

public struct EngineCapabilityRegistry: Codable, Sendable {
    public let macOSVersion: String
    public let diskImages2Available: Bool
    public let rclone: [RcloneInstallation]
    public let fuseTReceipts: [String]
    public let macFUSEReceipts: [String]
    public let macFUSEFSKitHostEligible: Bool

    public static func inspect() async throws -> Self {
        async let installations = RcloneDependencies.discover()
        return try await withCheckedThrowingContinuation { (reply: CheckedContinuation<HostEvidence, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                reply.resume(with: Result { try hostEvidence() })
            }
        }.combine(with: installations)
    }

    private struct HostEvidence {
        let version: OperatingSystemVersion
        let diskImages2: Bool
        let fuseT: [String]
        let macFUSE: [String]

        func combine(with installations: [RcloneInstallation]) -> EngineCapabilityRegistry {
            EngineCapabilityRegistry(
                macOSVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                diskImages2Available: diskImages2, rclone: installations,
                fuseTReceipts: fuseT, macFUSEReceipts: macFUSE, macFUSEFSKitHostEligible: version.majorVersion >= 26
            )
        }
    }

    private static func hostEvidence() throws -> HostEvidence {
        let receipts = try ToolProcess.run("/usr/sbin/pkgutil", ["--pkgs"])
        guard receipts.status == 0 else { throw SharedDependencyError.unavailable }
        let identifiers = String(decoding: receipts.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline).map(String.init)
        let disks = try ToolProcess.run(DiskImages.diskutil, ["image", "attach", "--help"])
        let help = String(decoding: disks.stdout, as: UTF8.self)
        return HostEvidence(
            version: ProcessInfo.processInfo.operatingSystemVersion,
            diskImages2: disks.status == 0 && help.contains("--noMount") && help.contains("--plist"),
            fuseT: identifiers.filter { $0.hasPrefix("org.fuse-t.") }.sorted(),
            macFUSE: identifiers.filter {
                let id = $0.lowercased()
                return id.hasPrefix("io.macfuse.") || id.hasPrefix("com.github.osxfuse.") ||
                    id.hasPrefix("com.github.macfuse.")
            }.sorted()
        )
    }
}
