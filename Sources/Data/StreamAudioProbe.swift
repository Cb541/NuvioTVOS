import Foundation

/// A missing/unsupported range or an incomplete container is never proof of absence.
enum StreamAudioVerification: Sendable, Equatable {
    case confirmedTrueHD, confirmedTrueHDAndEAC3, confirmedEAC3, noPreferredAudio, unknown

    var hasTrueHD: Bool { self == .confirmedTrueHD || self == .confirmedTrueHDAndEAC3 }
    var hasEAC3: Bool { self == .confirmedEAC3 || self == .confirmedTrueHDAndEAC3 }
    var priority: Int { hasTrueHD ? 2 : (hasEAC3 ? 1 : 0) }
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

/// Small, short-lived byte ranges only. No torrent resolve, no whole-file fallback,
/// no credentials or signed URLs written to storage.
actor StreamAudioProbe {
    static let shared = StreamAudioProbe()
    private let byteLimit = 512 * 1024
    private struct Cached {
        let result: StreamAudioVerification
        let expires: Date
    }
    private var cache: [URL: Cached] = [:]

    func verify(_ url: URL) async -> StreamAudioVerification {
        if let hit = cache[url], hit.expires > Date() { return hit.result }
        let result = await Self.probe(url, limit: byteLimit)
        guard !Task.isCancelled else { return .unknown }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[url] = Cached(result: result, expires: Date().addingTimeInterval(result == .unknown ? 45 : 3600))
        return result
    }

    private static func probe(_ url: URL, limit: Int) async -> StreamAudioVerification {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let first = await read(url, start: 0, limit: limit) else { return .unknown }
        let check = StreamAudioMetadata.inspect(first.data)
        if check.result != .unknown { return check.result }
        guard let next = check.nextOffset, next < first.total, !Task.isCancelled,
              let second = await read(url, start: next, limit: limit),
              second.total == first.total else { return .unknown }
        return StreamAudioMetadata.inspect(second.data, allowContinuation: false).result
    }

    private static func read(_ url: URL, start: Int, limit: Int) async -> (data: Data, total: Int)? {
        guard !Task.isCancelled, start >= 0, start <= Int.max - limit else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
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
