import XCTest
@testable import Nuvio

final class MDBListBackportTests: XCTestCase {
    func testSourceIsAvailableOnlyWhenConnected() {
        XCTAssertFalse(TrackingSources.availableWatchProgressSources(connected: []).contains(.mdblist))
        XCTAssertEqual(TrackingSources.effectiveWatchProgressSource(.mdblist, connected: []), .local)
        XCTAssertEqual(TrackingSources.effectiveWatchProgressSource(.mdblist, connected: [.mdblist]), .mdblist)
    }

    func testPlaybackProgressUsesRuntimeWhenAvailable() {
        let item = MDBListClient.PlaybackEntry(contentId: "tt1234567", contentType: .movie, season: nil,
            episode: nil, progressPercent: 25, runtimeMinutes: 120, updatedAt: Date(), playbackId: nil)
        let progress = RemoteProgressService.progress(from: item)
        XCTAssertEqual(progress?.positionSeconds, 1800)
        XCTAssertEqual(progress?.durationSeconds, 7200)
    }

    func testImportedProgressMapsToLocalEpisodeAndPreservesDuration() {
        let remote = WatchProgress(contentId: "tt1234567", contentType: "series",
            videoId: "tt1234567:2:4", season: 2, episode: 4,
            positionSeconds: 45, durationSeconds: 100, updatedAt: Date(), percentageOnly: true)
        let mapped = LibraryStore.mappedMDBListProgress(remote, contentId: "tmdb:42",
                                                       episodeVideoId: "custom-episode-204")
        XCTAssertEqual(mapped.contentId, "tmdb:42")
        XCTAssertEqual(mapped.videoId, "custom-episode-204")
        var previous = mapped
        previous.durationSeconds = 2400
        previous.positionSeconds = 120
        previous.percentageOnly = false
        let merged = LibraryStore.preservingKnownDuration(mapped, previous: previous)
        XCTAssertEqual(merged.durationSeconds, 2400)
        XCTAssertEqual(merged.positionSeconds, 1080, accuracy: 0.001)
        XCTAssertEqual(merged.percentageOnly, false)
    }

    func testNestedPlaybackCanUseShowSeasonAndDisplayTitle() throws {
        let data = Data(#"[{"id":12,"type":"episode","progress":40,"updated_at_ts":1735689600000,"show":{"title":"Example","ids":{"imdb":"tt1234567"},"season":{"number":2,"episode":{"number":4,"runtime":24}}}}]"#.utf8)
        let item = try XCTUnwrap(MDBListClient.decodePlayback(data).first)
        XCTAssertEqual(item.title, "Example")
        XCTAssertEqual(item.season, 2)
        XCTAssertEqual(item.episode, 4)
        XCTAssertEqual(item.runtimeMinutes, 24)
        XCTAssertEqual(item.updatedAt, Date(timeIntervalSince1970: 1735689600))
    }

    func testUndatedPlaybackDoesNotInventANewWatchTimestamp() {
        let item = MDBListClient.PlaybackEntry(contentId: "tt1234567", contentType: .movie, season: nil,
            episode: nil, progressPercent: 25, runtimeMinutes: nil, updatedAt: nil, playbackId: nil)
        XCTAssertEqual(RemoteProgressService.progress(from: item)?.updatedAt, .distantPast)
    }

    func testCompanionHandoffAndReceipt() throws {
        let session = ExternalPlaybackSession(id: UUID(), createdAt: Date(),
            contentId: "tt1234567", contentType: "series", videoId: "episode4",
            season: 2, episode: 4, imdbId: "tt1234567")
        let callback = try XCTUnwrap(session.callbackURL)
        let handoff = try XCTUnwrap(ExternalPlayer.nuvioNative.playbackURL(
            for: "https://example.invalid/movie.mkv", title: "Example",
            resumePercent: 35, callbackURL: callback))
        let params = URLComponents(url: handoff, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(params?.first(where: { $0.name == "callback" })?.value, callback.absoluteString)
        XCTAssertEqual(params?.first(where: { $0.name == "resumePercent" })?.value, "35.0")
        XCTAssertNil(params?.first(where: { $0.name == "resume" }))
        let valid = try XCTUnwrap(URL(string: callback.absoluteString + "&position=120&duration=1800"))
        let receipt = try XCTUnwrap(ExternalPlaybackReceipt.parse(valid))
        XCTAssertEqual(receipt.sessionId, session.id)
        XCTAssertEqual(receipt.position, 120)
        XCTAssertEqual(receipt.duration, 1800)
        for args in ["&position=nan&duration=1800", "&position=2000&duration=1800",
                     "&position=120&duration=0", "&position=120&position=130&duration=1800"] {
            let invalid = try XCTUnwrap(URL(string: callback.absoluteString + args))
            XCTAssertNil(ExternalPlaybackReceipt.parse(invalid))
        }
    }

    func testGroupedWatchedResponse() throws {
        let data = Data("""
        {"movies":[{"movie":{"ids":{"imdbid":"tt1234567"}},"last_watched_at":"2025-01-02T03:04:05Z"}],
         "episodes":[{"episode":{"season":2,"number":4,"show":{"ids":{"tmdbid":12345}}},"last_watched_at":"2025-01-03T03:04:05Z"}],
         "pagination":{"offset":0,"limit":1000,"has_more":false}}
        """.utf8)
        let rows = try MDBListClient.decodeWatchedHistory(data)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].contentId, "tt1234567")
        XCTAssertEqual(rows[1].contentId, "tmdb:12345")
        XCTAssertEqual(rows[1].season, 2)
        XCTAssertEqual(rows[1].episode, 4)
    }

    func testNestedPlaybackResponse() throws {
        let data = Data("""
        [{"id":10,"type":"episode","progress":27.5,"paused_at":"2025-01-02T03:04:05Z",
          "episode":{"season":3,"number":2},"show":{"ids":{"imdbid":"tt1234567"},"runtime":50}}]
        """.utf8)
        let row = try XCTUnwrap(MDBListClient.decodePlayback(data).first)
        XCTAssertEqual(row.contentId, "tt1234567")
        XCTAssertEqual(row.season, 3)
        XCTAssertEqual(row.episode, 2)
        XCTAssertEqual(row.progressPercent, 27.5)
        XCTAssertNil(row.runtimeMinutes)
    }

    func testEpisodeWriteUsesNestedIds() throws {
        let result = try XCTUnwrap(MDBListClient.watchedPayload(
            contentId: "tt1234567", contentType: .series, imdbId: nil,
            season: 3, episode: 2, isWatched: true, watchedAt: Date(timeIntervalSince1970: 0)))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
        let shows = try XCTUnwrap(json?["shows"] as? [[String: Any]])
        XCTAssertEqual((shows.first?["ids"] as? [String: Any])?["imdb"] as? String, "tt1234567")
        let seasons = try XCTUnwrap(shows.first?["seasons"] as? [[String: Any]])
        let episodes = try XCTUnwrap(seasons.first?["episodes"] as? [[String: Any]])
        XCTAssertEqual(episodes.first?["number"] as? Int, 2)
    }

    func testDeviceAuthorizationUsesDocumentedScopeAndClientID() {
        XCTAssertEqual(MDBListClient.deviceAuthorizationFields(clientId: " example-id\n"),
                       ["client_id": "example-id", "scope": "write"])
        XCTAssertEqual(MDBListClient.deviceTokenFields(deviceCode: "issued-code", clientId: " example-id "),
                       ["client_id": "example-id",
                        "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                        "device_code": "issued-code"])
    }

    func testHistoryCursorAndHeaderContinuation() throws {
        let cursor = Data(#"{"movies":[],"episodes":[],"pagination":{"limit":1000,"next_cursor":"next+cursor"}}"#.utf8)
        XCTAssertEqual(try MDBListClient.nextHistoryQuery(paginationData: cursor, previous: ["limit":"1000"]),
                       ["limit":"1000","cursor":"next+cursor"])
        let empty = Data(#"{"movies":[],"episodes":[],"pagination":{"limit":1000,"next_cursor":null}}"#.utf8)
        XCTAssertNil(try MDBListClient.nextHistoryQuery(paginationData: empty, previous: ["limit":"1000","cursor":"old"]))
        XCTAssertEqual(try MDBListClient.nextHistoryQuery(paginationData: empty, headerCursor: "header", previous: ["limit":"1000"]),
                       ["limit":"1000","cursor":"header"])
        XCTAssertThrowsError(try MDBListClient.nextHistoryQuery(paginationData: cursor, previous: ["cursor":"next+cursor","limit":"1000"]))
    }

    func testHistoryOffsetCompatibilityAndSummaryOnlyPage() throws {
        let old = Data(#"{"movies":[],"episodes":[],"pagination":{"offset":0,"limit":1000,"has_more":true}}"#.utf8)
        XCTAssertEqual(try MDBListClient.nextHistoryQuery(paginationData: old, previous: ["limit":"1000"]),
                       ["limit":"1000","offset":"1000"])
        let summary = Data(#"{"shows":[{"show":{"ids":{"tmdb":42}},"last_watched_at":"2025-01-02T03:04:05Z"}],"seasons":[]}"#.utf8)
        XCTAssertTrue(try MDBListClient.decodeWatchedHistory(summary).isEmpty)
        XCTAssertThrowsError(try MDBListClient.decodeWatchedHistory(Data(#"{"error":"invalid token"}"#.utf8)))
    }

    func testPlaybackAcceptsNumericStringsAndSkipsMalformedRow() throws {
        let data = Data(#"[{"id":"12","type":"episode","progress":"37.5","runtime":"50","episode":{"season":"2","number":"4"},"show":{"ids":{"tmdb":12345}}},42]"#.utf8)
        let rows = try MDBListClient.decodePlayback(data)
        let item = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(item.progressPercent, 37.5)
        XCTAssertEqual(item.runtimeMinutes, 50)
        XCTAssertEqual(item.season, 2)
        XCTAssertEqual(item.episode, 4)
        XCTAssertEqual(item.playbackId, 12)
    }

    func testHistoryAcceptsNumericStringEpisodeNumbers() throws {
        let data = Data(#"{"episodes":[{"last_watched_at":"2025-01-02T03:04:05Z","episode":{"season":"2","number":"4","show":{"ids":{"tmdb":12345}}}},42]}"#.utf8)
        let rows = try MDBListClient.decodeWatchedHistory(data)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.season, 2)
        XCTAssertEqual(rows.first?.episode, 4)
    }

    func testSyncSnapshotKeepsIndependentOutcomes() {
        let partial = MDBListClient.SyncSnapshot(playback: .failure(.http(.playback, 403)), history: .success([]))
        XCTAssertFalse(partial.bothUnauthorized)
        XCTAssertNoThrow(try partial.history.get())
        let unauthorized = MDBListClient.SyncSnapshot(playback: .failure(.http(.playback, 401)),
                                                      history: .failure(.http(.history, 401)))
        XCTAssertTrue(unauthorized.bothUnauthorized)
    }

    func testDevicePollingReportsRejectedClientInsteadOfExpiredCode() {
        let response = Data(#"{"error":"invalid_client"}"#.utf8)
        guard case .failed(.invalidClient) = MDBListClient.devicePollResult(status: 401, data: response)
        else { return XCTFail("Expected client configuration error") }
    }

    func testDevicePollingSeparatesPendingAndExpiry() {
        let pending = Data(#"{"error":"authorization_pending"}"#.utf8)
        guard case .pending = MDBListClient.devicePollResult(status: 400, data: pending)
        else { return XCTFail("Pending approval is not an expiry") }
        let expired = Data(#"{"error":"expired_token"}"#.utf8)
        guard case .failed(.expired) = MDBListClient.devicePollResult(status: 400, data: expired)
        else { return XCTFail("Expected genuine expiration") }
    }

    func testDevicePollingRecognizesCommaSeparatedScopes() {
        let response = Data(#"{"access_token":"test","refresh_token":"test-refresh","token_type":"Bearer","scope":"read,write","expires_in":3600}"#.utf8)
        guard case .authorized(let tokens) = MDBListClient.devicePollResult(status: 200, data: response)
        else { return XCTFail("Expected valid token receipt") }
        XCTAssertEqual(tokens.expiresIn, 3600)
    }
    func testDevicePollingAcceptsPublicClientTokenWithArrayScopes() {
        let response = Data(#"{"access_token":"test","token_type":"Bearer","scope":["read","write"],"expires_in":"3600"}"#.utf8)
        guard case .authorized(let tokens) = MDBListClient.devicePollResult(status: 200, data: response)
        else { return XCTFail("Expected usable access-only token") }
        XCTAssertEqual(tokens.refreshToken, "")
        XCTAssertEqual(tokens.expiresIn, 3600)
    }

    func testDevicePollingDoesNotDiscardReadOnlyGrantAsExpired() {
        let response = Data(#"{"access_token":"test","scope":"read"}"#.utf8)
        guard case .failed(.invalidTokenResponse) = MDBListClient.devicePollResult(status: 200, data: response)
        else { return XCTFail("Expected missing write permission error") }
    }
}
