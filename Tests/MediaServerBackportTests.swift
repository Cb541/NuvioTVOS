import XCTest
@testable import Nuvio

final class MediaServerBackportTests: XCTestCase {
    func testServerReferenceRoundTrip() {
        let ref = ServerItemRef(connectionId: "local", itemId: "movie:100%")
        XCTAssertEqual(ServerItemRef.parse(ref.encode()), ref)
        XCTAssertNil(ServerItemRef.parse("tt1234567"))
    }

    func testNormalizeAddressStripsWebPathAndQuery() {
        XCTAssertEqual(normalizeMediaServerAddress("https://example.com/web/index.html?token=test"), "https://example.com")
        XCTAssertNil(normalizeMediaServerAddress("ftp://example.com"))
        XCTAssertNil(normalizeMediaServerAddress("https://name:password@example.com"))
    }
}
