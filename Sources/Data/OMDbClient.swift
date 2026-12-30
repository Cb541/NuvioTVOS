import Foundation
import Observation

/// Separate optional metadata provider. Credentials are local to the selected profile's Keychain.
@Observable
@MainActor
final class OMDbSettingsStore: PreferenceStore {
    init() { super.init(namespace: "omdb") }
    override var secureKeys: Set<String> { ["omdb_api_key"] }
    var enabled: Bool {
        get { bool("omdb_enabled", default: false) }
        set { setBool("omdb_enabled", newValue) }
    }
    var apiKey: String {
        get { secureString("omdb_api_key", default: "") }
        set { setSecureString("omdb_api_key", newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    var titleRatings: Bool {
        get { bool("omdb_title_ratings", default: true) }
        set { setBool("omdb_title_ratings", newValue) }
    }
    var episodeRatings: Bool {
        get { bool("omdb_episode_ratings", default: true) }
        set { setBool("omdb_episode_ratings", newValue) }
    }
    var isUsable: Bool { enabled && !apiKey.isEmpty }
}

struct OMDbEpisodeRating: Decodable, Sendable {
    let title: String
    let episodeNumber: String
    let rating: String?
    let imdbID: String?
    enum CodingKeys: String, CodingKey {
        case title = "Title", episodeNumber = "Episode", rating = "imdbRating", imdbID
    }

    static func score(_ raw: String?) -> Double? {
        guard let raw, let value = Double(raw), value.isFinite, value > 0, value <= 10 else { return nil }
        return value
    }

    static func normalized(_ title: String) -> String {
        title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    /// Never attach a score solely by season/episode numbering when an add-on uses another cut.
    /// Use a known episode IMDb ID, or the matching episode title and season/episode number.
    static func merge(_ ratings: [OMDbEpisodeRating], into videos: [Video], season: Int) -> [Video] {
        videos.map { video in
            guard video.season == season, let number = video.episode else { return video }
            let name = normalized(video.name ?? video.title ?? "")
            guard let entry = ratings.first(where: {
                let exactID = $0.imdbID.map { !$0.isEmpty && $0 == video.id } ?? false
                return exactID || (Int($0.episodeNumber) == number && !name.isEmpty && normalized($0.title) == name)
            }), let score = score(entry.rating) else { return video }
            var updated = video
            updated.omdbRating = score
            return updated
        }
    }
}

actor OMDbClient {
    static let shared = OMDbClient()
    private struct Reply: Decodable {
        let Response: String?
        let imdbRating: String?
        let Episodes: [OMDbEpisodeRating]?
    }
    private var cache: [String: (Date, Reply)] = [:]
    private var activeKey: String?
    private let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    static func isIMDbID(_ value: String) -> Bool {
        value.hasPrefix("tt") && value.count > 2 &&
            value.dropFirst(2).allSatisfy { $0.isASCII && $0.isNumber }
    }

    func titleRating(imdbId: String, apiKey: String) async -> Double? {
        let response = await query(imdbId: imdbId, season: nil, apiKey: apiKey)
        return OMDbEpisodeRating.score(response?.imdbRating)
    }

    func seasonRatings(imdbId: String, season: Int, apiKey: String) async -> [OMDbEpisodeRating] {
        guard season > 0 else { return [] }
        return await query(imdbId: imdbId, season: season, apiKey: apiKey)?.Episodes ?? []
    }

    private func query(imdbId: String, season: Int?, apiKey: String) async -> Reply? {
        guard !apiKey.isEmpty, Self.isIMDbID(imdbId) else { return nil }
        if activeKey != apiKey { activeKey = apiKey; cache.removeAll() }
        let key = imdbId + ":" + (season.map(String.init) ?? "title")
        if let (date, reply) = cache[key], Date().timeIntervalSince(date) < 3600 { return reply }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "www.omdbapi.com"
        parts.path = "/"
        parts.queryItems = [
            URLQueryItem(name: "apikey", value: apiKey),
            URLQueryItem(name: "i", value: imdbId),
            URLQueryItem(name: "r", value: "json")
        ]
        if let season { parts.queryItems?.append(URLQueryItem(name: "Season", value: String(season))) }
        guard let url = parts.url else { return nil }
        // Do not log URLs: OMDb authenticates via the query string.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let reply = try? JSONDecoder().decode(Reply.self, from: data),
                  reply.Response == "True" else { return nil }
            if activeKey == apiKey {
                if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
                cache[key] = (Date(), reply)
            }
            return reply
        } catch { return nil }
    }
}
