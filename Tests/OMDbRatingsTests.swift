import XCTest
@testable import Nuvio

final class OMDbRatingsTests: XCTestCase {
    func testValidRatings() {
        XCTAssertEqual(OMDbEpisodeRating.score("8.9"), 8.9)
        XCTAssertNil(OMDbEpisodeRating.score("N/A"))
        XCTAssertNil(OMDbEpisodeRating.score("12"))
        XCTAssertNil(OMDbEpisodeRating.score("nan"))
    }

    func testIMDbIDValidation() {
        XCTAssertTrue(OMDbClient.isIMDbID("tt1234567"))
        XCTAssertFalse(OMDbClient.isIMDbID("tt12:1:2"))
        XCTAssertFalse(OMDbClient.isIMDbID("tmdb:123"))
    }

    func testTitleNormalization() {
        XCTAssertEqual(OMDbEpisodeRating.normalized("Épisode: One!"), OMDbEpisodeRating.normalized("episode one"))
    }

    func testCardScale() {
        XCTAssertEqual(PosterFocusStyle.lift.scale(landscape: false), 1.065, accuracy: 0.0001)
        XCTAssertEqual(PosterFocusStyle.lift.scale(landscape: true), 1.045, accuracy: 0.0001)
    }
}
