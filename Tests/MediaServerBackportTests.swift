import XCTest
@testable import Nuvio

final class MediaServerBackportTests: XCTestCase {
    func testPlexLinkPinUsesFourCharactersAndServerExpiry() throws {
        let now = Date(timeIntervalSince1970: 100)
        let data = Data(#"{"id":123,"code":"A7B2","expiresIn":30}"#.utf8)
        let pin = try PlexAccountClient.decodeLinkPin(data, now: now)
        XCTAssertEqual(pin.id, 123)
        XCTAssertEqual(pin.code, "A7B2")
        XCTAssertEqual(pin.expiresAt, now.addingTimeInterval(30))
    }

    func testPlexRejectsLongOrExpiredLinkCode() {
        let longPin = Data(#"{"id":123,"code":"long-browser-pin","expiresIn":600}"#.utf8)
        let expiredPin = Data(#"{"id":123,"code":"A7B2","expiresIn":0}"#.utf8)
        XCTAssertThrowsError(try PlexAccountClient.decodeLinkPin(longPin))
        XCTAssertThrowsError(try PlexAccountClient.decodeLinkPin(expiredPin))
    }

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
