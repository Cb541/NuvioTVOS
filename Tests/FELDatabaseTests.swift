import Foundation
import XCTest
@testable import Nuvio

final class FELDatabaseTests: XCTestCase {
    func testPublicListAndStableIdentifiers() throws {
        let fixture = """
        [
          {"id":1423191,"title":"Sample Film","imdb_id":"tt35538033","mediatype":"movie","release_year":2026,"adult":0},
          {"id":1423191,"title":"Duplicate","imdb_id":"tt35538033","mediatype":"movie","adult":0},
          {"id":77,"title":"Another","imdb_id":"tt35538033","mediatype":"movie","adult":0},
          {"id":4,"title":"No IMDb","imdb_id":"invalid","mediatype":"movie","adult":false},
          {"id":5,"title":"Not a movie","mediatype":"tv","adult":0},
          {"id":6,"title":"Excluded","mediatype":"movie","adult":1},
          {"id":7,"title":"Excluded too","mediatype":"movie","adult":true},
          {"id":8,"title":" ","mediatype":"movie"},
          {"title":"Malformed"},
          null
        ]
        """
        let decoded = try FELDatabasePayload.decode(Data(fixture.utf8))
        let movies = FELDatabasePayload.unique(decoded)
        XCTAssertEqual(movies.map(\.id), ["tt35538033", "tmdb:4"])
        let movie = try XCTUnwrap(movies.first)
        XCTAssertEqual(movie.title, "Sample Film")
        XCTAssertEqual(movie.releaseYear, 2026)
        XCTAssertEqual(movie.poster, "https://images.metahub.space/poster/medium/tt35538033/img")
        XCTAssertTrue(movie.matches(contentID: "tmdb:1423191", imdbID: nil))
        XCTAssertTrue(movie.matches(contentID: "other:42", imdbID: "TT35538033"))
        XCTAssertTrue(movie.matches(contentID: "tt35538033", imdbID: nil))
        XCTAssertFalse(movie.matches(contentID: "Sample Film", imdbID: nil))
        XCTAssertFalse(movie.matches(contentID: "tt35538034", imdbID: "tt35538034"))
        XCTAssertNil(movies.last?.poster)
    }

    func testListsUseOnlyKnownPublicJSONEndpoints() {
        XCTAssertEqual(FELDatabaseList.browseLists, [.latest, .released, .upcoming])
        XCTAssertNil(FELDatabaseList.released.sourceURL)
        for list in [FELDatabaseList.latest, .catalogue, .upcoming] {
            XCTAssertEqual(list.sourceURL?.absoluteString,
                "https://raw.githubusercontent.com/delosdinh/kodi-fel-list/main/fel-\(list.rawValue).json")
        }
    }

    func testEmptyListAndInvalidTopLevel() throws {
        XCTAssertTrue(try FELDatabasePayload.decode(Data("[]".utf8)).isEmpty)
        XCTAssertThrowsError(try FELDatabasePayload.decode(Data("{}".utf8)))
    }
}
