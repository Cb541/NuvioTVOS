import Foundation
import UIKit

/// Third-party tvOS players Nuvio can hand a stream to.
///
/// This is the practical answer to AVFoundation's container coverage: Infuse, VLC and the others
/// bring their own demuxers, so an MKV that the system player refuses opens fine in them.
///
/// The trade-off is real and worth knowing: a hand-off carries only a URL. Per-stream request
/// headers cannot travel with it, so a debrid link that needs an `Authorization` or `Referer`
/// header will fail in an external player even though it plays internally. Nuvio says so at the
/// point of choice rather than letting it fail silently.
enum ExternalPlayer: String, CaseIterable, Identifiable, Codable, Sendable {
    case infuse
    case vlc
    case nplayer
    case senplayer
    case nativePlayer = "nativeplayer"
    case nuvioNative = "nuvio-native"
    case outplayer

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .infuse: return "Infuse"
        case .vlc: return "VLC"
        case .nplayer: return "nPlayer"
        case .senplayer: return "SenPlayer"
        case .nativePlayer: return "Native Player"
        case .nuvioNative: return "Nuvio Player (Native)"
        case .outplayer: return "Outplayer"
        }
    }

    var summary: String {
        switch self {
        case .infuse: return "Broad container and codec support, Firecore"
        case .vlc: return "Plays essentially anything, VideoLAN"
        case .nplayer: return "Hardware-accelerated, wide format support"
        case .senplayer: return "Dolby Vision and wide-format external playback"
        case .nativePlayer: return "Native tvOS playback with TrueHD Atmos, DTS:X and Dolby Vision"
        case .nuvioNative: return "Your custom external Apple TV player with recent history and resume"
        case .outplayer: return "Lightweight MKV-capable player"
        }
    }

    /// Scheme probed with `canOpenURL`, and declared in `LSApplicationQueriesSchemes`.
    var probeScheme: String {
        switch self {
        case .infuse: return "infuse"
        case .vlc: return "vlc-x-callback"
        case .nplayer: return "nplayer"
        case .senplayer: return "senplayer"
        case .nativePlayer: return "nativeplayer"
        case .nuvioNative: return "nuvio-player"
        case .outplayer: return "outplayer"
        }
    }

    /// Whether this player accepts a sidecar subtitle URL on its callback. nPlayer and Outplayer
    /// take a bare stream URL and nothing else, so a track cannot travel with the hand-off.
    var acceptsSubtitleURL: Bool {
        switch self {
        case .infuse, .vlc, .nativePlayer, .nuvioNative: return true
        case .nplayer, .senplayer, .outplayer: return false
        }
    }

    /// Builds the hand-off URL. Infuse and VLC take an x-callback-url with the stream as a query
    /// parameter; nPlayer and Outplayer concatenate the stream onto their scheme directly.
    ///
    /// `subtitleURL` is the addon track the viewer had selected, forwarded when
    /// `external_player_forward_subtitles` is on. Without it the hand-off silently drops the
    /// subtitles — the external player only sees the video URL and has no idea a track was chosen.
    func playbackURL(for stream: String, title: String?, subtitleURL: String? = nil,
                     contentId: String? = nil, videoId: String? = nil,
                     artworkURL: String? = nil, resumeSeconds: Double? = nil,
                     resumePercent: Double? = nil, callbackURL: URL? = nil) -> URL? {
        guard let encoded = stream.addingPercentEncoding(
            withAllowedCharacters: .externalPlayerArgument
        ) else { return nil }
        let encodedSubtitle = subtitleURL?.nilIfBlank?.addingPercentEncoding(
            withAllowedCharacters: .externalPlayerArgument
        )

        switch self {
        case .infuse:
            var string = "infuse://x-callback-url/play?url=\(encoded)"
            if let title, let encodedTitle = title.addingPercentEncoding(
                withAllowedCharacters: .externalPlayerArgument
            ) {
                string += "&name=\(encodedTitle)"
            }
            if let encodedSubtitle { string += "&sub=\(encodedSubtitle)" }
            return URL(string: string)
        case .vlc:
            var string = "vlc-x-callback://x-callback-url/stream?url=\(encoded)"
            if let encodedSubtitle { string += "&sub=\(encodedSubtitle)" }
            return URL(string: string)
        case .nplayer:
            // nPlayer takes the raw URL appended to its scheme, not percent-encoded.
            return URL(string: "nplayer-\(stream)")
        case .senplayer:
            // SenPlayer uses the x-callback-url handoff and expects the stream
            // as the percent-encoded `url` query parameter.
            return URL(string: "senplayer://x-callback-url/play?url=\(encoded)")
        case .nativePlayer:
            // Native Player mirrors Infuse's x-callback handoff. Title and an optional
            // sidecar subtitle can travel with the resolved stream URL.
            var string = "nativeplayer://x-callback-url/play?url=\(encoded)"
            if let title, let encodedTitle = title.addingPercentEncoding(
                withAllowedCharacters: .externalPlayerArgument
            ) {
                string += "&name=\(encodedTitle)"
            }
            if let encodedSubtitle { string += "&sub=\(encodedSubtitle)" }
            return URL(string: string)
        case .nuvioNative:
            var link = URLComponents()
            link.scheme = "nuvio-player"
            link.host = "stream"
            var items = [URLQueryItem(name: "url", value: stream)]
            if let title { items.append(URLQueryItem(name: "title", value: title)) }
            if let subtitleURL { items.append(URLQueryItem(name: "sub", value: subtitleURL)) }
            if let contentId { items.append(URLQueryItem(name: "contentId", value: contentId)) }
            if let videoId { items.append(URLQueryItem(name: "videoId", value: videoId)) }
            if let artworkURL { items.append(URLQueryItem(name: "artwork", value: artworkURL)) }
            if let resumeSeconds, resumeSeconds.isFinite, resumeSeconds > 0 {
                items.append(URLQueryItem(name: "resume", value: String(resumeSeconds)))
            }
            // The custom player can append position/duration to this callback on exit.
            // Older builds ignore these additional arguments and continue to play normally.
            if let resumePercent, resumePercent.isFinite, resumePercent > 0, resumePercent < 100 {
                items.append(URLQueryItem(name: "resumePercent", value: String(resumePercent)))
            }
            if let callbackURL {
                items.append(URLQueryItem(name: "callback", value: callbackURL.absoluteString))
            }
            link.queryItems = items
            return link.url
        case .outplayer:
            return URL(string: "outplayer://\(stream)")
        }
    }
}

extension CharacterSet {
    /// Everything that must survive as data inside a query parameter — notably `&`, `?` and `=`,
    /// which appear in debrid and CDN links and would otherwise split the callback URL.
    static let externalPlayerArgument: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}

@MainActor
enum ExternalPlayerLauncher {
    /// Players actually installed on this device. An uninstalled player is never offered, so the
    /// list is short and every entry works.
    static var installed: [ExternalPlayer] {
        ExternalPlayer.allCases.filter { isInstalled($0) }
    }

    static func isInstalled(_ player: ExternalPlayer) -> Bool {
        // tvOS can report false for some custom URL schemes even when the app is installed.
        // SenPlayer and Native Player both have verified x-callback handoffs, so keep them
        // available in the external-player list.
        if player == .senplayer || player == .nativePlayer {
            return true
        }

        guard let probe = URL(string: "\(player.probeScheme)://") else { return false }
        return UIApplication.shared.canOpenURL(probe)
    }

    /// The single path for both automatic external selection and the Play With dialog.
    @discardableResult
    static func openPlayback(
        _ player: ExternalPlayer, playback: PlaybackRequest,
        subtitleURL: String?, library: LibraryStore, watchedThreshold: Double
    ) -> Bool {
        let progress = library.progress(forVideoId: playback.videoId)
        let resumable = progress.flatMap { $0.isInProgress(threshold: watchedThreshold) ? $0 : nil }
        // An account may supply only a fraction. Sending synthetic seconds would seek
        // to the wrong place; the companion player will convert the fraction once duration is known.
        let seconds: Double? = resumable.flatMap { $0.percentageOnly == true ? nil : $0.positionSeconds }
        let percent: Double? = resumable.flatMap { $0.percentageOnly == true ? $0.fraction * 100 : nil }
        let session = player == .nuvioNative ? library.beginExternalPlayback(playback) : nil
        let opened = open(player, stream: playback.streamURL, title: playback.title,
                          subtitleURL: subtitleURL, contentId: playback.contentId,
                          videoId: playback.videoId, artworkURL: playback.poster ?? playback.backdrop,
                          resumeSeconds: seconds, resumePercent: percent,
                          callbackURL: session?.callbackURL)
        if !opened, let session { library.cancelExternalPlayback(session.id) }
        return opened
    }

    @discardableResult
    static func open(
        _ player: ExternalPlayer,
        stream: String,
        title: String?,
        subtitleURL: String? = nil,
        contentId: String? = nil,
        videoId: String? = nil,
        artworkURL: String? = nil,
        resumeSeconds: Double? = nil,
        resumePercent: Double? = nil,
        callbackURL: URL? = nil
    ) -> Bool {
        guard let url = player.playbackURL(for: stream, title: title,
                                          subtitleURL: subtitleURL,
                                          contentId: contentId,
                                          videoId: videoId,
                                          artworkURL: artworkURL,
                                          resumeSeconds: resumeSeconds,
                                          resumePercent: resumePercent,
                                          callbackURL: callbackURL) else {
            return false
        }

        if player != .senplayer && player != .nativePlayer && !UIApplication.shared.canOpenURL(url) {
            return false
        }

        UIApplication.shared.open(url)
        return true
    }
}


// MARK: - Companion progress handoff

struct ExternalPlaybackSession: Codable {
    let id: UUID
    let createdAt: Date
    let contentId: String
    let contentType: String
    let videoId: String
    let season: Int?
    let episode: Int?
    let imdbId: String?

    var callbackURL: URL? {
        var components = URLComponents()
        components.scheme = "nuvio"
        components.host = "external-playback"
        components.queryItems = [URLQueryItem(name: "session", value: id.uuidString)]
        return components.url
    }
}

/// The companion app sends seconds for the position and media duration when leaving playback.
/// It cannot set a title ID, timestamp, watched flag or account token.
struct ExternalPlaybackReceipt: Equatable {
    let sessionId: UUID
    let position: Double
    let duration: Double

    static func parse(_ url: URL) -> ExternalPlaybackReceipt? {
        guard url.scheme?.lowercased() == "nuvio",
              url.host?.lowercased() == "external-playback",
              url.path.isEmpty || url.path == "/",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? {
            let entries = query.filter { $0.name == name }
            return entries.count == 1 ? entries[0].value : nil
        }
        guard let sessionId = value("session").flatMap(UUID.init(uuidString:)),
              let position = value("position").flatMap(Double.init),
              let duration = value("duration").flatMap(Double.init),
              position.isFinite, duration.isFinite, position >= 0,
              duration > 0, duration <= 7 * 24 * 60 * 60,
              position <= duration + 2 else { return nil }
        return ExternalPlaybackReceipt(sessionId: sessionId, position: min(position, duration), duration: duration)
    }
}
