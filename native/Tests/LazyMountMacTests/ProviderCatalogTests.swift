import Foundation
import XCTest
@testable import LazyMountMac

@MainActor
final class ProviderCatalogTests: XCTestCase {
    let minimal = """
        [{"Name":"webdav","Description":"WebDAV","Hide":false,"Options":[
        {"Name":"url","Help":"Endpoint","Type":"string","Required":true,"IsPassword":false,
          "Sensitive":false,"Hide":0,"Advanced":false,"Exclusive":false},
        {"Name":"pass","Help":"Password","Type":"string","Required":false,"IsPassword":true,
          "Sensitive":true,"Hide":0,"Advanced":false,"Exclusive":false},
        {"Name":"no_check_certificate","Help":"TLS policy","Type":"bool","Required":false,"IsPassword":false,
          "Sensitive":false,"Hide":0,"Advanced":true,"Exclusive":false}]}]
        """

    func testCatalogClassifiesCredentialAndRejectsUnsafeEndpoint() throws {
        let catalog = try RcloneProviderCatalog.decode(Data(minimal.utf8))
        let provider = try XCTUnwrap(catalog[.webDAV])
        let fields = provider.fields(advanced: true)
        XCTAssertEqual(fields.map(\.kind), [.endpoint, .secret])
        XCTAssertTrue(fields[0].accepts("https://example.org/dav"))
        XCTAssertFalse(fields[0].accepts("http://example.org/dav"))
        XCTAssertFalse(fields[0].accepts("https://user:password@example.org/dav"))
        XCTAssertFalse(fields[0].accepts("https://example.org/dav?token=sample"))
        XCTAssertFalse(fields[0].accepts(""))
    }

    func testDuplicateProviderAndUnsafeIdentifierAreRejected() throws {
        let duplicated = "[" + minimal.dropFirst().dropLast() + "," + minimal.dropFirst().dropLast() + "]"
        XCTAssertThrowsError(try RcloneProviderCatalog.decode(Data(duplicated.utf8)))
        XCTAssertThrowsError(try RcloneProviderCatalog.decode(Data(minimal.replacingOccurrences(
            of: "\"Name\":\"webdav\"", with: "\"Name\":\";run\"").utf8)))
    }

    func testInstalledRcloneCatalog() async throws {
        guard ProcessInfo.processInfo.environment["LAZYMOUNT_TEST_RCLONE_CATALOG"] == "1"
        else { throw XCTSkip("Set LAZYMOUNT_TEST_RCLONE_CATALOG=1 to query the installed Rclone") }
        let catalog = try await RcloneProviderCatalog.discover()
        XCTAssertGreaterThan(catalog.definitions.count, 50)
        let s3 = try XCTUnwrap(catalog[.s3])
        XCTAssertTrue(s3.fields(advanced: true, variant: "Minio").contains { $0.name == "endpoint" })
        XCTAssertNotNil(catalog[.webDAV])
        XCTAssertNotNil(catalog[.sftp])
    }
}
