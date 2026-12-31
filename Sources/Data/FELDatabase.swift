import Foundation

/// Public, community-maintained disc metadata, not a streaming provider.
/// Appz4Fun's research is repackaged into daily JSON lists by delosdinh:
/// https://github.com/delosdinh/kodi-fel-list
/// No media URLs, API key, account data, or title-specific query is sent.
enum FELDatabaseList: String, Hashable, Sendable {
    case latest, catalogue, released, upcoming

    static let browseLists: [Self] = [.latest, .released, .upcoming]

    var label: String {
        switch self {
        case .latest: return "Latest releases"
        case .catalogue: return "Catalogue"
        case .released: return "All released"
        case .upcoming: return "Upcoming editions"
        }
    }

    var sourceURL: URL? {
        guard self != .released else { return nil }
        return URL(string: "https://raw.githubusercontent.com/delosdinh/kodi-fel-list/main/fel-\(rawValue).json")
    }
}

struct FELDatabaseMovie: Decodable, Hashable, Identifiable, Sendable {
    let tmdbID: Int
    let title: String
    let imdbID: String?
    let releaseYear: Int?
    var id: String { imdbID ?? "tmdb:\(tmdbID)" }

    private enum CodingKeys: String, CodingKey {
        case tmdbID = "id", title, imdbID = "imdb_id", releaseYear = "release_year"
        case mediaType = "mediatype", adult
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decodeIfPresent(String.self, forKey: .mediaType)
        let adult = (try? c.decode(Int.self, forKey: .adult)) == 1 || (try? c.decode(Bool.self, forKey: .adult)) == true
        let rawID = try c.decode(Int.self, forKey: .tmdbID)
        let name = try c.decode(String.self, forKey: .title).trimmingCharacters(in: .whitespacesAndNewlines)
        guard type == "movie", !adult, rawID > 0, !name.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .title, in: c, debugDescription: "Not an eligible movie")
        }
        tmdbID = rawID
        title = name
        imdbID = Self.validIMDb((try? c.decode(String.self, forKey: .imdbID)) ?? "")
        releaseYear = try? c.decode(Int.self, forKey: .releaseYear)
    }

    static func validIMDb(_ raw: String) -> String? {
        let value = raw.lowercased()
        guard value.range(of: #"^tt[0-9]{5,12}$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    /// Exact stable IDs only. Never infer FEL from similarly named films.
    func matches(contentID: String, imdbID candidate: String?) -> Bool {
        if let mine = imdbID, Self.validIMDb(candidate ?? "") == mine || Self.validIMDb(contentID) == mine { return true }
        return contentID.lowercased() == "tmdb:\(tmdbID)"
    }

    // Stremio's public documented Cinemeta artwork URL format. Detail
    // metadata and playback are still resolved by the user's existing addons.
    var poster: String? { imdbID.map { "https://images.metahub.space/poster/medium/\($0)/img" } }
}

enum FELDatabasePayload {
    private struct Row: Decodable {
        let value: FELDatabaseMovie?
        init(from decoder: Decoder) throws { value = try? FELDatabaseMovie(from: decoder) }
    }

    static func decode(_ data: Data) throws -> [FELDatabaseMovie] {
        try JSONDecoder().decode([Row].self, from: data).compactMap(\.value)
    }

    static func unique(_ movies: [FELDatabaseMovie]) -> [FELDatabaseMovie] {
        var seenTMDB = Set<Int>()
        var seenIMDb = Set<String>()
        return movies.filter { movie in
            guard !seenTMDB.contains(movie.tmdbID),
                  movie.imdbID.map({ !seenIMDb.contains($0) }) ?? true else { return false }
            seenTMDB.insert(movie.tmdbID)
            if let imdb = movie.imdbID { seenIMDb.insert(imdb) }
            return true
        }
    }
}

actor FELDatabase {
    static let shared = FELDatabase()
    private struct Snapshot {
        let movies: [FELDatabaseMovie]
        let updated: Date
    }
    private var cache: [FELDatabaseList: Snapshot] = [:]
    private var requests: [FELDatabaseList: Task<[FELDatabaseMovie], Error>] = [:]
    private var failures: [FELDatabaseList: Date] = [:]
    private static let ttl: TimeInterval = 12 * 3600
    private static let sizeLimit = 4 * 1024 * 1024

    func movies(_ list: FELDatabaseList, forceRefresh: Bool = false) async throws -> [FELDatabaseMovie] {
        if list == .released {
            async let latest = movies(.latest, forceRefresh: forceRefresh)
            async let older = movies(.catalogue, forceRefresh: forceRefresh)
            let (newest, remaining) = try await (latest, older)
            return FELDatabasePayload.unique(newest + remaining)
        }
        if !forceRefresh, let hit = cache[list], Date().timeIntervalSince(hit.updated) < Self.ttl { return hit.movies }
        if let pending = requests[list] {
            do { return try await pending.value }
            catch {
                if let hit = cache[list] { return hit.movies }
                throw error
            }
        }
        if !forceRefresh, let recent = failures[list], Date().timeIntervalSince(recent) < 60 {
            if let hit = cache[list] { return hit.movies }
            throw URLError(.cannotLoadFromNetwork)
        }
        let task = Task { try await Self.fetch(list) }
        requests[list] = task
        defer { requests[list] = nil }
        do {
            let result = try await task.value
            cache[list] = Snapshot(movies: result, updated: Date())
            failures[list] = nil
            return result
        } catch {
            failures[list] = Date()
            // Stale public metadata remains useful if temporarily offline.
            if let hit = cache[list] { return hit.movies }
            throw error
        }
    }

    /// Only already-released disc lists qualify for this title-level badge.
    /// An unavailable list produces no claim; there is no negative badge.
    func hasKnownEdition(contentID: String, imdbID: String?) async -> Bool {
        async let latest = try? movies(.latest)
        async let catalogue = try? movies(.catalogue)
        let (a, b) = await (latest, catalogue)
        return ((a ?? []) + (b ?? [])).contains { $0.matches(contentID: contentID, imdbID: imdbID) }
    }

    private static func fetch(_ list: FELDatabaseList) async throws -> [FELDatabaseMovie] {
        guard let url = list.sourceURL else { throw URLError(.badURL) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= Int64(sizeLimit) else { throw URLError(.badServerResponse) }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < sizeLimit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return FELDatabasePayload.unique(try FELDatabasePayload.decode(data))
    }
}
