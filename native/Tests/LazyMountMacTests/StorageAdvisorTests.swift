import XCTest
@testable import LazyMountMac

final class StorageAdvisorTests: XCTestCase {
    func testAPFSSemanticsExcludeCloudAndRequireVerifiedSMBBackingForImage() {
        let evidence = StorageAdvisor.Evidence(verifiedReadEngines: [.rcloneNFS, .diskImages2],
                                               existingFUSEProfile: true, verifiedImageOverSMBRead: false,
                                               diskImages2Available: true, rcloneNFSAvailable: true)
        let advice = StorageAdvisor.choices(for: .applicationAPFS, evidence: evidence)
        XCTAssertEqual(advice.map(\.option), [.localAPFS, .imageOverSMB])
        XCTAssertEqual(advice.last?.canSetUp, false)
        XCTAssertEqual(advice.last?.verifiedRead, false)
        XCTAssertEqual(StorageAdvisor.choices(for: .developmentData, evidence: evidence).map(\.option), [.localAPFS])
    }

    func testCloudRankingUsesAvailableNFSAndDoesNotRecommendAnUnknownFUSEInstall() {
        var evidence = StorageAdvisor.Evidence(verifiedReadEngines: [], existingFUSEProfile: false,
                                               verifiedImageOverSMBRead: false, diskImages2Available: false,
                                               rcloneNFSAvailable: false)
        XCTAssertEqual(StorageAdvisor.choices(for: .cloud, evidence: evidence).map(\.option), [.localAPFS, .rcloneNFS])
        evidence.rcloneNFSAvailable = true
        XCTAssertEqual(StorageAdvisor.choices(for: .cloud, evidence: evidence).map(\.option), [.rcloneNFS, .localAPFS])
    }
}
