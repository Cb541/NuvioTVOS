import Foundation
import XCTest
@testable import Nuvio

final class StreamAudioMetadataTests: XCTestCase {
    private func ebml(_ id: [UInt8], _ data: Data) -> Data {
        // Test fixtures deliberately use one-byte sizes.
        precondition(data.count < 127)
        return Data(id + [UInt8(0x80 + data.count)]) + data
    }

    private func track(_ codec: String, type: UInt8 = 2) -> Data {
        ebml([0xAE], ebml([0x83], Data([type])) + ebml([0x86], Data(codec.utf8)))
    }

    private func mkv(_ tracks: Data) -> Data {
        ebml([0x1A, 0x45, 0xDF, 0xA3], Data()) +
        ebml([0x18, 0x53, 0x80, 0x67], ebml([0x16, 0x54, 0xAE, 0x6B], tracks))
    }

    private func box(_ name: String, _ payload: Data) -> Data {
        let length = UInt32(payload.count + 8)
        let bytes = [UInt8(length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                     UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)]
        return Data(bytes) + Data(name.utf8) + payload
    }

    private func mp4Track(_ codec: String, handler: String = "soun") -> Data {
        let hdlr = box("hdlr", Data(repeating: 0, count: 8) + Data(handler.utf8))
        let sample = box(codec, Data(repeating: 0, count: 28))
        let stsd = box("stsd", Data([0, 0, 0, 0, 0, 0, 0, 1]) + sample)
        return box("trak", box("mdia", hdlr + box("minf", box("stbl", stsd))))
    }

    private func mp4(_ tracks: Data) -> Data {
        box("ftyp", Data("isom".utf8)) + box("moov", tracks)
    }

    func testMatroskaRequiresActualAudioTrack() {
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_EAC3"))).result, .confirmedEAC3)
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_AC3") + track("A_EAC3"))).result, .confirmedEAC3)
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_AC3") + track("A_TRUEHD"))).result, .confirmedTrueHD)
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_EAC3", type: 1) + track("A_AAC"))).result, .noPreferredAudio)
        XCTAssertEqual(StreamAudioMetadata.inspect(Data("A_EAC3 DDP Atmos".utf8)).result, .unknown)
    }

    func testTrueHDAndEAC3Priority() {
        let both = StreamAudioMetadata.inspect(mkv(track("A_EAC3") + track("A_TRUEHD"))).result
        XCTAssertEqual(both, .confirmedTrueHDAndEAC3)
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_TRUEHD") + track("A_EAC3"))).result, both)
        XCTAssertEqual(StreamAudioMetadata.inspect(mkv(track("A_TRUEHD", type: 1) + track("A_AAC"))).result, .noPreferredAudio)
        XCTAssertEqual(StreamAudioMetadata.inspect(Data("A_TRUEHD Atmos".utf8)).result, .unknown)
        XCTAssertTrue(both.hasTrueHD && both.hasEAC3)
        XCTAssertGreaterThan(both.priority, StreamAudioVerification.confirmedEAC3.priority)
        XCTAssertGreaterThan(StreamAudioVerification.confirmedEAC3.priority, StreamAudioVerification.unknown.priority)
        XCTAssertEqual(StreamAudioMetadata.inspect(mp4(mp4Track("mlpa"))).result, .noPreferredAudio)
    }

    func testMP4RequiresAudioSampleEntry() {
        XCTAssertEqual(StreamAudioMetadata.inspect(mp4(mp4Track("ec-3"))).result, .confirmedEAC3)
        XCTAssertEqual(StreamAudioMetadata.inspect(mp4(mp4Track("ac-3") + mp4Track("ec-3"))).result, .confirmedEAC3)
        XCTAssertEqual(StreamAudioMetadata.inspect(mp4(mp4Track("ac-3") + mp4Track("ec-3", handler: "vide"))).result, .noPreferredAudio)
        XCTAssertEqual(StreamAudioMetadata.inspect(mp4(mp4Track("enca"))).result, .unknown)
    }

    func testTruncatedHeadersRemainUnverified() {
        for fixture in [mkv(track("A_EAC3")), mkv(track("A_EAC3") + track("A_TRUEHD")), mp4(mp4Track("ec-3"))] {
            for count in 0..<fixture.count {
                XCTAssertEqual(StreamAudioMetadata.inspect(Data(fixture.prefix(count))).result, .unknown)
            }
        }
    }

    func testMatroskaCanFollowSeekHeadToTracks() {
        let header = ebml([0x1A, 0x45, 0xDF, 0xA3], Data())
        let segment = Data([0x18, 0x53, 0x80, 0x67, 0xFF])
        let seek = ebml([0x4D, 0xBB],
                        ebml([0x53, 0xAB], Data([0x16, 0x54, 0xAE, 0x6B])) +
                        ebml([0x53, 0xAC], Data([0x04, 0x00, 0x00])))
        let seekHead = ebml([0x11, 0x4D, 0x9B, 0x74], seek)
        let result = StreamAudioMetadata.inspect(header + segment + seekHead)
        XCTAssertEqual(result.result, .unknown)
        XCTAssertEqual(result.nextOffset, header.count + segment.count + 262_144)
        let tracks = ebml([0x16, 0x54, 0xAE, 0x6B], track("A_EAC3"))
        XCTAssertEqual(StreamAudioMetadata.inspect(tracks, allowContinuation: false).result, .confirmedEAC3)
    }

    func testMP4CanSkipLargeMediaBox() {
        let header = box("ftyp", Data("isom".utf8))
        // mdat declares 256 KiB but the prefix has no media payload.
        let mdat = Data([0x00, 0x04, 0x00, 0x00]) + Data("mdat".utf8)
        let result = StreamAudioMetadata.inspect(header + mdat)
        XCTAssertEqual(result.result, .unknown)
        XCTAssertEqual(result.nextOffset, header.count + 262_144)
        let movie = box("moov", mp4Track("ec-3"))
        XCTAssertEqual(StreamAudioMetadata.inspect(movie, allowContinuation: false).result, .confirmedEAC3)
    }
}
