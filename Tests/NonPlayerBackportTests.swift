import XCTest
@testable import Nuvio

final class NonPlayerBackportTests: XCTestCase {
    func testSeasonPackSelectsRequestedEpisode() {
        let paths = ["Show.S02E03.mkv", "Show.S02E04.mkv"]
        XCTAssertEqual(DebridFileSelection.select(paths: paths, sizes: [100, 300],
            isPlayable: { _ in true }, fileIndex: 1, filenames: [], season: 2, episode: 3), 0)
        XCTAssertNil(DebridFileSelection.select(paths: paths, sizes: [100, 300],
            isPlayable: { _ in true }, fileIndex: 1, filenames: [], season: 2, episode: 6))
    }

    func testEncodedPosterTemplatePlaceholders() {
        XCTAssertEqual(CustomPosterURL.decodingPlaceholders("https://example.com/%7Bimdb_id%7D/%7Bshape%7D?a=%20"),
                       "https://example.com/{imdb_id}/{shape}?a=%20")
    }
}
