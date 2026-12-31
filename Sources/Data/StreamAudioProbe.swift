import Foundation
#if os(tvOS)
import Libdovi
#endif

/// A missing/unsupported range or an incomplete container is never proof of absence.
enum StreamAudioVerification: Sendable, Equatable {
    case confirmedTrueHD, confirmedTrueHDAndEAC3, confirmedEAC3, noPreferredAudio, unknown

    var hasTrueHD: Bool { self == .confirmedTrueHD || self == .confirmedTrueHDAndEAC3 }
    var hasEAC3: Bool { self == .confirmedEAC3 || self == .confirmedTrueHDAndEAC3 }
    var priority: Int { hasTrueHD ? 2 : (hasEAC3 ? 1 : 0) }
}

/// Explicit names are a hint, never verified metadata. Generic P7/DV labels
/// are probe candidates but receive no FEL priority.
enum StreamFELHint: Int, Sendable {
    case none, possible, listed

    static func inspect(_ text: String) -> Self {
        func matches(_ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let dolby = matches(#"\b(?:dv|dovi|dolby[ ._-]*vision|p[ ._-]*7|profile[ ._-]*7|remux)\b"#)
        let fel = matches(#"\b(?:fel|full[ ._-]*enhancement[ ._-]*layer)\b"#)
        let mel = matches(#"\bmel\b"#)
        let negative = matches(#"\b(?:no|non|without)[ ._-]*fel\b|\bfel[ ._-]*(?:removed|stripped|disabled|not)\b"#)
        if fel && !mel && !negative && (dolby || text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "FEL") {
            return .listed
        }
        return dolby || fel || mel ? .possible : .none
    }
}

enum StreamFELVerification: Sendable, Equatable {
    case unknown, fel, felMetadata, mel, otherProfile

    var isConclusive: Bool { self != .unknown && self != .felMetadata }
    func priority(hint: StreamFELHint) -> Int {
        switch self {
        case .fel: return 2
        case .felMetadata: return 1
        case .unknown: return hint == .listed ? 1 : 0
        case .mel, .otherProfile: return 0
        }
    }
}

struct StreamMediaVerification: Sendable, Equatable {
    var audio: StreamAudioVerification = .unknown
    var fel: StreamFELVerification = .unknown
}

/// Stable combined tiers; checked FEL wins, audio remains the tie-breaker.
enum StreamMediaPriority {
    static func rank(fel: StreamFELVerification, hint: StreamFELHint,
                     audio: StreamAudioVerification, preferFEL: Bool, preferAudio: Bool) -> Int {
        (preferFEL ? fel.priority(hint: hint) * 3 : 0) + (preferAudio ? audio.priority : 0)
    }
}

/// A bounded scan of actual HEVC UNSPEC62 NALs inside a Matroska Cluster.
/// The existing libdovi validates the complete, CRC-protected RPU and reads
/// its NLQ enhancement type. A Profile 7 header alone is NOT proof of FEL.
enum StreamFELMetadata {
    static func classifyRPU(_ nalu: Data) -> StreamFELVerification {
        #if os(tvOS)
        return nalu.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress,
                  let rpu = dovi_parse_unspec62_nalu(bytes, raw.count) else { return .unknown }
            defer { dovi_rpu_free(rpu) }
            guard let header = dovi_rpu_get_header(rpu) else { return .unknown }
            defer { dovi_rpu_free_header(header) }
            guard header.pointee.guessed_profile != 0 else { return .unknown }
            guard header.pointee.guessed_profile == 7 else { return .otherProfile }
            guard let type = header.pointee.el_type else { return .unknown }
            switch String(cString: type) {
            case "FEL": return .fel
            case "MEL": return .mel
            default: return .unknown
            }
        }
        #else
        // Native Swift package tests inject a classifier. The tvOS target
        // imports and links the pinned Libdovi framework unconditionally.
        return .unknown
        #endif
    }

    struct Evidence {
        var result: StreamFELVerification = .unknown
        var hasEnhancementPicture = false

        mutating func merge(_ next: Evidence) {
            hasEnhancementPicture = hasEnhancementPicture || next.hasEnhancementPicture
            if next.result == .fel || (next.result == .mel && result != .fel) ||
                (next.result == .otherProfile && result == .unknown) {
                result = next.result
            }
        }

        var verification: StreamFELVerification {
            result == .fel && !hasEnhancementPicture ? .felMetadata : result
        }
    }

    // Walk actual length-prefixed NAL units inside an unlaced Matroska video
    // block. Require an embedded EL VCL NAL as well as a validated FEL RPU.
    // An RPU preserved after stripping the EL is not a verified FEL stream.
    static func inspectAccessUnit(_ bytes: [UInt8], start: Int, end: Int,
        classify: (Data) -> StreamFELVerification) -> Evidence {
        guard start >= 0, end <= bytes.count, start < end else { return Evidence() }
        var best = Evidence()
        for width in [4, 2, 1] {
            var evidence = Evidence()
            var position = start
            var attempts = 0
            while end - position >= width {
                let length = bytes[position..<(position + width)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                position += width
                guard length >= 2, length <= UInt64(end - position) else { break }
                let next = position + Int(length)
                if bytes[position] == 0x7C, bytes[position + 1] == 0x01,
                   length >= 25, length <= 65_536,
                   bytes[position + 2] == 0x19, bytes[position + 3] == 0x08, bytes[position + 4] == 0x09 {
                    evidence.merge(Evidence(result: classify(Data(bytes[position..<next]))))
                    attempts += 1
                    if attempts >= 16 { break }
                } else if bytes[position] == 0x7E, bytes[position + 1] == 0x01, length > 4 {
                    let embeddedType = (bytes[position + 2] >> 1) & 0x3F
                    if bytes[position + 2] & 0x80 == 0 && embeddedType <= 31 &&
                        bytes[position + 3] & 0x07 != 0 {
                        evidence.hasEnhancementPicture = true
                    }
                }
                position = next
            }
            // Don't combine EL evidence from a guessed framing with metadata
            // from a different framing. The 4-byte layout is usual for MKV.
            if evidence.result != .unknown { return evidence }
            if width == 4 { best = evidence }
        }
        return best
    }

}

/// Read only container headers. Never demux/decode media or trust filename strings.
enum StreamAudioMetadata {
    private struct Element {
        let id: UInt64
        let start: Int
        let end: Int? // unknown-length EBML element
    }

    private static func vint(_ bytes: [UInt8], _ offset: inout Int, _ limit: Int,
                             identifier: Bool) -> UInt64? {
        guard offset < limit, bytes[offset] != 0 else { return nil }
        let first = bytes[offset]
        let length = first.leadingZeroBitCount + 1
        guard length <= (identifier ? 4 : 8), length <= limit - offset else { return nil }
        let mask = UInt8(0xFF >> length)
        var value = UInt64(identifier ? first : first & mask)
        for index in 1..<length {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        offset += length
        if !identifier && value == (UInt64(1) << (7 * length)) - 1 { return UInt64.max }
        return value
    }

    private static func element(_ bytes: [UInt8], _ offset: inout Int, _ limit: Int) -> Element? {
        guard let id = vint(bytes, &offset, limit, identifier: true),
              let size = vint(bytes, &offset, limit, identifier: false) else { return nil }
        if size == UInt64.max { return Element(id: id, start: offset, end: nil) }
        guard size <= UInt64(Int.max - offset) else { return nil }
        return Element(id: id, start: offset, end: offset + Int(size))
    }

    struct FELPlan {
        let offset: Int?
        let cluster: ElementRange?
        let profile7: Bool
        let isMatroska: Bool
    }

    struct ElementRange {
        let start: Int
        let end: Int
    }

    /// Inspect track-level BlockAdditionMapping for a DV configuration (a
    /// profile-7 hint only), and locate the first actual Segment Cluster.
    private static func hasProfile7Mapping(_ bytes: [UInt8], _ tracks: Element) -> Bool {
        guard let end = tracks.end, end <= bytes.count else { return false }
        var pos = tracks.start
        while pos < end {
            guard let entry = element(bytes, &pos, end), let entryEnd = entry.end,
                  entryEnd <= end else { return false }
            if entry.id == 0xAE {
                var child = entry.start
                var hevc = false
                var profile7 = false
                while child < entryEnd {
                    guard let field = element(bytes, &child, entryEnd), let fieldEnd = field.end,
                          fieldEnd <= entryEnd else { break }
                    if field.id == 0x86 {
                        hevc = bytes[field.start..<fieldEnd].elementsEqual("V_MPEGH/ISO/HEVC".utf8)
                    } else if field.id == 0x41E4 { // BlockAdditionMapping
                        var item = field.start
                        var isDV = false
                        var configP7 = false
                        while item < fieldEnd {
                            guard let f = element(bytes, &item, fieldEnd), let fEnd = f.end,
                                  fEnd <= fieldEnd else { break }
                            if f.id == 0x41E7 { // BlockAddIDType
                                let type = bytes[f.start..<fEnd]
                                isDV = type.elementsEqual("dvcC".utf8) || type.elementsEqual("dvvC".utf8)
                            } else if f.id == 0x41ED, fEnd - f.start >= 4 {
                                configP7 = bytes[f.start + 2] >> 1 == 7 &&
                                           bytes[f.start + 3] & 0x02 != 0
                            }
                            item = fEnd
                        }
                        profile7 = profile7 || (isDV && configP7)
                    }
                    child = fieldEnd
                }
                if hevc && profile7 { return true }
            }
            pos = entryEnd
        }
        return false
    }

    static func felPlan(_ data: Data, continuation: Bool = false) -> FELPlan {
        let bytes = Array(data)
        var position = 0
        var limit = bytes.count
        if !continuation {
            guard let header = element(bytes, &position, limit), header.id == 0x1A45DFA3,
                  let end = header.end, end <= limit else {
                return FELPlan(offset: nil, cluster: nil, profile7: false, isMatroska: false)
            }
            position = end
            guard let segment = element(bytes, &position, limit), segment.id == 0x18538067 else {
                return FELPlan(offset: nil, cluster: nil, profile7: false, isMatroska: false)
            }
            limit = min(limit, segment.end ?? limit)
        }
        var profile7 = false
        while position < limit {
            let start = position
            guard let entry = element(bytes, &position, limit) else { break }
            if entry.id == 0x1F43B675 { // Cluster, may extend beyond this range
                return FELPlan(offset: start, cluster: ElementRange(start: entry.start,
                    end: min(limit, entry.end ?? limit)), profile7: profile7, isMatroska: true)
            }
            if entry.id == 0x1654AE6B {
                profile7 = profile7 || hasProfile7Mapping(bytes, entry)
            }
            guard let end = entry.end else { break }
            if end >= limit {
                // Skip a declared large attachment/metadata element without
                // downloading it. The next read still has to locate a Cluster.
                return FELPlan(offset: end, cluster: nil, profile7: profile7, isMatroska: true)
            }
            position = end
        }
        return FELPlan(offset: nil, cluster: nil, profile7: profile7, isMatroska: true)
    }

    static func inspectFEL(_ data: Data, plan: FELPlan,
                           classify: (Data) -> StreamFELVerification = StreamFELMetadata.classifyRPU) -> StreamFELVerification {
        guard let cluster = plan.cluster, cluster.start < cluster.end,
              cluster.end <= data.count else { return .unknown }
        let bytes = Array(data)
        var tracks: [UInt64: StreamFELMetadata.Evidence] = [:]
        var position = cluster.start
        var blocks = 0

        func inspectBlock(_ block: Element, limit: Int) {
            var payload = block.start
            let end = min(block.end ?? limit, limit)
            guard let track = vint(bytes, &payload, end, identifier: false), track > 0,
                  track != UInt64.max, end - payload > 3 else { return }
            // Skip signed relative timestamp, then read flags. HEVC pictures
            // normally use unlaced blocks; other lacing remains unknown.
            let flags = bytes[payload + 2]
            guard flags & 0x06 == 0 else { return }
            payload += 3
            let evidence = StreamFELMetadata.inspectAccessUnit(bytes, start: payload, end: end, classify: classify)
            if evidence.result != .unknown || evidence.hasEnhancementPicture {
                tracks[track, default: StreamFELMetadata.Evidence()].merge(evidence)
            }
        }

        while position < cluster.end, blocks < 512 {
            guard let item = element(bytes, &position, cluster.end) else { break }
            let end = min(item.end ?? cluster.end, cluster.end)
            if item.id == 0xA3 { // SimpleBlock
                inspectBlock(item, limit: end)
                blocks += 1
            } else if item.id == 0xA0 { // BlockGroup
                var child = item.start
                while child < end {
                    guard let block = element(bytes, &child, end) else { break }
                    if block.id == 0xA1 {
                        inspectBlock(block, limit: min(block.end ?? end, end))
                        blocks += 1
                        break
                    }
                    guard let next = block.end, next <= end else { break }
                    child = next
                }
            }
            if tracks.values.contains(where: { $0.verification == .fel }) { return .fel }
            guard let next = item.end, next <= cluster.end else { break }
            position = next
        }
        if tracks.values.contains(where: { $0.verification == .felMetadata }) { return .felMetadata }
        if tracks.values.contains(where: { $0.verification == .mel }) { return .mel }
        if tracks.values.contains(where: { $0.verification == .otherProfile }) { return .otherProfile }
        return .unknown
    }

    private static func matroskaTracks(_ bytes: [UInt8], _ tracks: Element) -> StreamAudioVerification {
        guard let end = tracks.end, end <= bytes.count else { return .unknown }
        var position = tracks.start
        var hasAudio = false
        var trueHD = false
        var eac3 = false
        while position < end {
            guard let track = element(bytes, &position, end),
                  let trackEnd = track.end, trackEnd <= end else { return .unknown }
            if track.id == 0xAE { // TrackEntry
                var child = track.start
                var audio = false
                var codec: String?
                while child < trackEnd {
                    guard let field = element(bytes, &child, trackEnd),
                          let fieldEnd = field.end, fieldEnd <= trackEnd else { return .unknown }
                    if field.id == 0x83 { // TrackType: audio = 2
                        let size = fieldEnd - field.start
                        guard (1...8).contains(size) else { return .unknown }
                        let value = bytes[field.start..<fieldEnd].reduce(UInt64(0)) {
                            ($0 << 8) | UInt64($1)
                        }
                        audio = value == 2
                    } else if field.id == 0x86 {
                        codec = String(bytes: bytes[field.start..<fieldEnd], encoding: .ascii)
                    }
                    child = fieldEnd
                }
                if audio {
                    guard let codec, !codec.isEmpty else { return .unknown }
                    hasAudio = true
                    if codec == "A_TRUEHD" { trueHD = true }
                    if codec == "A_EAC3" { eac3 = true }
                }
            }
            position = trackEnd
        }
        if trueHD { return eac3 ? .confirmedTrueHDAndEAC3 : .confirmedTrueHD }
        if eac3 { return .confirmedEAC3 }
        return hasAudio ? .noPreferredAudio : .unknown
    }

    private static func tracksSeekPosition(_ bytes: [UInt8], _ seekHead: Element) -> Int? {
        guard let end = seekHead.end, end <= bytes.count else { return nil }
        var position = seekHead.start
        while position < end {
            guard let seek = element(bytes, &position, end),
                  let seekEnd = seek.end, seekEnd <= end else { return nil }
            if seek.id == 0x4DBB { // Seek
                var targetTracks = false
                var relative: UInt64?
                var child = seek.start
                while child < seekEnd {
                    guard let field = element(bytes, &child, seekEnd),
                          let fieldEnd = field.end, fieldEnd <= seekEnd else { return nil }
                    if field.id == 0x53AB { // SeekID
                        targetTracks = bytes[field.start..<fieldEnd].elementsEqual([0x16, 0x54, 0xAE, 0x6B])
                    } else if field.id == 0x53AC { // SeekPosition, relative to Segment payload
                        let length = fieldEnd - field.start
                        guard (1...8).contains(length) else { return nil }
                        relative = bytes[field.start..<fieldEnd].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    }
                    child = fieldEnd
                }
                if targetTracks, let relative, relative <= UInt64(Int.max) { return Int(relative) }
            }
            position = seekEnd
        }
        return nil
    }

    private static func matroska(_ bytes: [UInt8]) -> (StreamAudioVerification, Int?) {
        var position = 0
        guard let header = element(bytes, &position, bytes.count), header.id == 0x1A45DFA3,
              let headerEnd = header.end, headerEnd <= bytes.count else { return (.unknown, nil) }
        position = headerEnd
        while position < bytes.count {
            guard let entry = element(bytes, &position, bytes.count) else { return (.unknown, nil) }
            if entry.id == 0x18538067 { // Segment
                let limit = min(bytes.count, entry.end ?? bytes.count)
                var next: Int?
                while position < limit {
                    guard let child = element(bytes, &position, limit) else { break }
                    if child.id == 0x1654AE6B { return (matroskaTracks(bytes, child), nil) }
                    if child.id == 0x114D9B74, let relative = tracksSeekPosition(bytes, child),
                       relative <= Int.max - entry.start {
                        let offset = entry.start + relative
                        if offset >= limit, offset < (entry.end ?? Int.max) { next = offset }
                    }
                    guard let end = child.end, end <= limit else { break }
                    position = end
                }
                return (.unknown, next)
            }
            guard let end = entry.end, end <= bytes.count else { return (.unknown, nil) }
            position = end
        }
        return (.unknown, nil)
    }

    private struct Box {
        let type: String
        let start: Int
        let end: Int
    }

    private static func uint(_ bytes: [UInt8], _ start: Int, _ count: Int) -> UInt64 {
        bytes[start..<(start + count)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private static func box(_ bytes: [UInt8], _ offset: Int, _ limit: Int) -> Box? {
        guard offset <= limit, limit - offset >= 8 else { return nil }
        let length = uint(bytes, offset, 4)
        guard let type = String(bytes: bytes[(offset + 4)..<(offset + 8)], encoding: .ascii) else {
            return nil
        }
        var header = 8
        var size = length
        if length == 1 {
            guard limit - offset >= 16 else { return nil }
            size = uint(bytes, offset + 8, 8)
            header = 16
        }
        // A zero-length box extends to EOF; this input may be only a prefix.
        guard size >= UInt64(header), size <= UInt64(Int.max - offset) else { return nil }
        return Box(type: type, start: offset + header, end: offset + Int(size))
    }

    private static func children(_ bytes: [UInt8], _ parent: Box) -> [Box]? {
        guard parent.end <= bytes.count else { return nil }
        var result: [Box] = []
        var offset = parent.start
        while offset < parent.end {
            guard let child = box(bytes, offset, parent.end), child.end <= parent.end else { return nil }
            result.append(child)
            offset = child.end
        }
        return result
    }

    private static func mp4Movie(_ bytes: [UInt8], _ movie: Box) -> StreamAudioVerification {
        guard let tracks = children(bytes, movie) else { return .unknown }
        var foundAudio = false
        var incomplete = false
        for track in tracks where track.type == "trak" {
            guard let media = children(bytes, track)?.first(where: { $0.type == "mdia" }),
                  let mediaChildren = children(bytes, media),
                  let handler = mediaChildren.first(where: { $0.type == "hdlr" }),
                  handler.end - handler.start >= 12 else { incomplete = true; continue }
            guard String(bytes: bytes[(handler.start + 8)..<(handler.start + 12)], encoding: .ascii) == "soun"
            else { continue }
            foundAudio = true
            guard let minf = mediaChildren.first(where: { $0.type == "minf" }),
                  let stbl = children(bytes, minf)?.first(where: { $0.type == "stbl" }),
                  let stsd = children(bytes, stbl)?.first(where: { $0.type == "stsd" }),
                  stsd.end - stsd.start >= 8 else { incomplete = true; continue }
            let count = uint(bytes, stsd.start + 4, 4)
            var offset = stsd.start + 8
            guard count > 0, count <= UInt64((stsd.end - offset) / 8) else { incomplete = true; continue }
            // ec-3 is the registered E-AC-3 sample entry. Spatial TrueHD
            // currently requires MKV; MP4 TrueHD does not earn spatial priority.
            // Encrypted entries are unverified.
            for _ in 0..<Int(count) {
                guard let entry = box(bytes, offset, stsd.end), entry.end <= stsd.end else {
                    incomplete = true
                    break
                }
                if entry.type == "ec-3" { return .confirmedEAC3 }
                if entry.type == "enca" { incomplete = true }
                offset = entry.end
            }
        }
        return foundAudio && !incomplete ? .noPreferredAudio : .unknown
    }

    /// Follow the Matroska SeekHead or skip a large MP4 mdat without reading video.
    /// The caller may make one additional range request at the declared boundary.
    static func inspect(_ data: Data, allowContinuation: Bool = true)
        -> (result: StreamAudioVerification, nextOffset: Int?) {
        let bytes = Array(data)
        guard bytes.count >= 8 else { return (.unknown, nil) }
        if bytes.prefix(4).elementsEqual([0x1A, 0x45, 0xDF, 0xA3]) {
            let parsed = matroska(bytes)
            return (parsed.0, allowContinuation ? parsed.1 : nil)
        }
        if !allowContinuation && bytes.prefix(4).elementsEqual([0x16, 0x54, 0xAE, 0x6B]) {
            var position = 0
            guard let tracks = element(bytes, &position, bytes.count) else { return (.unknown, nil) }
            return (matroskaTracks(bytes, tracks), nil)
        }
        var offset = 0
        var hasMP4Header = !allowContinuation
        while let entry = box(bytes, offset, bytes.count) {
            if entry.type == "ftyp" || entry.type == "styp" { hasMP4Header = true }
            if entry.type == "moov", hasMP4Header { return (mp4Movie(bytes, entry), nil) }
            if entry.end > bytes.count {
                return (.unknown, hasMP4Header && allowContinuation && entry.type == "mdat" ? entry.end : nil)
            }
            offset = entry.end
        }
        return (.unknown, nil)
    }
}

/// Small, short-lived header and FEL sample ranges only. No torrent resolve, no whole-file fallback,
/// no credentials or signed URLs written to storage.
actor StreamAudioProbe {
    static let shared = StreamAudioProbe()
    private let byteLimit = 512 * 1024
    private let felByteLimit = 4 * 1024 * 1024
    private struct CacheKey: Hashable {
        let url: URL
        let checkFEL: Bool
        let likelyDV: Bool
    }
    private struct Cached {
        let result: StreamMediaVerification
        let expires: Date
    }
    private var cache: [CacheKey: Cached] = [:]

    func verify(_ url: URL) async -> StreamAudioVerification {
        await verifyMedia(url, checkFEL: false, likelyDV: false).audio
    }

    func verifyMedia(_ url: URL, checkFEL: Bool, likelyDV: Bool) async -> StreamMediaVerification {
        let key = CacheKey(url: url, checkFEL: checkFEL, likelyDV: likelyDV)
        if let hit = cache[key], hit.expires > Date() { return hit.result }
        let result = await Self.probe(url, limit: byteLimit, felLimit: felByteLimit,
                                      checkFEL: checkFEL, likelyDV: likelyDV)
        guard !Task.isCancelled else { return StreamMediaVerification() }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        let verified = result.audio != .unknown && (!checkFEL || result.fel.isConclusive)
        cache[key] = Cached(result: result, expires: Date().addingTimeInterval(verified ? 3600 : 45))
        return result
    }

    private static func probe(_ url: URL, limit: Int, felLimit: Int,
                              checkFEL: Bool, likelyDV: Bool) async -> StreamMediaVerification {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let first = await read(url, start: 0, limit: limit) else { return StreamMediaVerification() }
        let check = StreamAudioMetadata.inspect(first.data)
        var audio = check.result
        if audio == .unknown, let next = check.nextOffset, next < first.total,
           !Task.isCancelled, let second = await read(url, start: next, limit: limit),
           second.total == first.total {
            audio = StreamAudioMetadata.inspect(second.data, allowContinuation: false).result
        }
        guard checkFEL, !Task.isCancelled else { return StreamMediaVerification(audio: audio) }
        let plan = StreamAudioMetadata.felPlan(first.data)
        guard plan.isMatroska else { return StreamMediaVerification(audio: audio) }
        var result = StreamAudioMetadata.inspectFEL(first.data, plan: plan)
        // Most sources cost only the same 512 KiB header read as before.
        // An explicit DV/P7/REMUX hint or real P7 config may justify one
        // additional range near the first video cluster, capped at 4 MiB.
        if result == .unknown || result == .felMetadata, likelyDV || plan.profile7 || result == .felMetadata,
           let offset = plan.offset, offset < first.total, !Task.isCancelled,
           let sample = await read(url, start: offset, limit: felLimit),
           sample.total == first.total {
            let samplePlan = StreamAudioMetadata.felPlan(sample.data, continuation: true)
            let sampled = StreamAudioMetadata.inspectFEL(sample.data, plan: samplePlan)
            if sampled != .unknown { result = sampled }
        }
        return StreamMediaVerification(audio: audio, fel: result)
    }

    private static func read(_ url: URL, start: Int, limit: Int) async -> (data: Data, total: Int)? {
        guard !Task.isCancelled, start >= 0, start <= Int.max - limit else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = limit > 512 * 1024 ? 6 : 4
        config.timeoutIntervalForResource = limit > 512 * 1024 ? 12 : 6
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(start + limit - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let range = http.value(forHTTPHeaderField: "Content-Range"),
                  range.lowercased().hasPrefix("bytes "),
                  (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
            else { return nil }
            let components = range.dropFirst(6).split(separator: "/")
            guard components.count == 2, let total = Int(components[1]) else { return nil }
            let bounds = components[0].split(separator: "-")
            guard bounds.count == 2, let lower = Int(bounds[0]), let upper = Int(bounds[1]),
                  lower == start, upper >= lower, upper < total, upper - lower < limit
            else { return nil }
            let expected = upper - lower + 1
            var data = Data()
            data.reserveCapacity(expected)
            for try await byte in bytes {
                guard !Task.isCancelled else { return nil }
                data.append(byte)
                if data.count == expected { break }
            }
            return data.count == expected ? (data, total) : nil
        } catch {
            return nil
        }
    }
}
