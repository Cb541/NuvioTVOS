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
}
