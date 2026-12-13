import Foundation

public enum StorageAdvisor {
    public enum Workload: String, CaseIterable, Identifiable, Sendable {
        case files, mediaArchive, applicationAPFS, developmentData, cloud
        public var id: String { rawValue }
    }

    public enum Option: String, CaseIterable, Identifiable, Sendable {
        case localAPFS, directSMB, imageOverSMB, rcloneNFS, rcloneFUSE
        public var id: String { rawValue }
        public var engine: StorageEngine? {
            switch self {
            case .localAPFS: nil
            case .directSMB: .netFS
            case .imageOverSMB: .diskImages2
            case .rcloneNFS: .rcloneNFS
            case .rcloneFUSE: .rcloneFUSE
            }
        }
    }

    public struct Evidence: Sendable {
        public var verifiedReadEngines: Set<StorageEngine>
        public var existingFUSEProfile: Bool
        public var verifiedImageOverSMBRead: Bool
        public var diskImages2Available: Bool
        public var rcloneNFSAvailable: Bool

        public init(verifiedReadEngines: Set<StorageEngine>, existingFUSEProfile: Bool, verifiedImageOverSMBRead: Bool,
                    diskImages2Available: Bool, rcloneNFSAvailable: Bool) {
            self.verifiedReadEngines = verifiedReadEngines
            self.existingFUSEProfile = existingFUSEProfile
            self.verifiedImageOverSMBRead = verifiedImageOverSMBRead
            self.diskImages2Available = diskImages2Available
            self.rcloneNFSAvailable = rcloneNFSAvailable
        }
    }

    public struct Choice: Identifiable, Sendable {
        public let option: Option
        public let verifiedRead: Bool
        public let canSetUp: Bool
        public var id: Option { option }
    }

    public static func choices(for workload: Workload, evidence: Evidence) -> [Choice] {
        let compatible: [Option]
        switch workload {
        case .files: compatible = [.directSMB, .localAPFS, .rcloneNFS, .rcloneFUSE]
        case .mediaArchive: compatible = [.directSMB, .rcloneNFS, .localAPFS, .rcloneFUSE]
        case .applicationAPFS: compatible = [.localAPFS, .imageOverSMB]
        case .developmentData: compatible = [.localAPFS]
        case .cloud: compatible = [.rcloneNFS, .rcloneFUSE, .localAPFS]
        }
        let ranked = compatible.enumerated().compactMap { index, option -> (score: Int, choice: Choice)? in
            if option == .rcloneFUSE && !evidence.existingFUSEProfile { return nil }
            if let engine = option.engine, engine.capabilities[.read] == .unsupported { return nil }
            let verifiedRead = option == .imageOverSMB ? evidence.verifiedImageOverSMBRead :
                option.engine.map(evidence.verifiedReadEngines.contains) ?? false
            let canSetUp: Bool
            switch option {
            case .localAPFS: canSetUp = true
            case .directSMB: canSetUp = true
            case .imageOverSMB: canSetUp = evidence.diskImages2Available && evidence.verifiedReadEngines.contains(.netFS)
            case .rcloneNFS: canSetUp = evidence.rcloneNFSAvailable
            case .rcloneFUSE: canSetUp = verifiedRead
            }
            let score = (compatible.count - index) * 10 + (verifiedRead ? 4 : 0) - (canSetUp ? 0 : 30)
            return (score, Choice(option: option, verifiedRead: verifiedRead, canSetUp: canSetUp))
        }
        return ranked.sorted { $0.score > $1.score }.map(\.choice)
    }
}
