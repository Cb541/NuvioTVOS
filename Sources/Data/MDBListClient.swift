import Foundation
import os

/// MDBList as a third tracking account, alongside Trakt and Simkl.
///
/// Port of the `data/mdblist` package upstream added between 1.0.0 and 1.1.0-beta.2 — thirty-five
/// files and the largest single addition of that window. **Deliberately not a line-for-line port**,
/// and the part left out is the bulk of it: upstream holds a durable snapshot of watched rows,
/// resume points and list contents, and keeps it current by polling `/sync/last_activities` for a
/// watermark and replaying `/sync/journal` deltas against it, with a full resync when the journal
/// answers 409.
///
/// That machinery serves their cached-snapshot design. Ours fetches when a screen appears — the
/// decision recorded in the parity audit for Trakt and Simkl both — so there is no snapshot for a
/// journal to be applied to, and the delta engine would be bookkeeping for a cache we do not keep.
/// What is ported is everything a viewer can see: the account, the lists, the resume points, the
/// watched marks, the writes and the scrobble.
///
/// Authentication is OAuth **device authorization**, the same shape as Trakt's, with one
/// difference that matters: MDBList's client id is registered by the viewer rather than shipped,
/// so it lives in Settings next to the Trakt and Simkl ones. Upstream reads theirs from a build
/// secret, which is blank in public source — as with Premiumize, the viewer supplying their own is
/// the only version of this that can work here.
actor MDBListClient {
    static let shared = MDBListClient()
    private let base = "https://api.mdblist.com"
    private let log = Logger(subsystem: "com.nuvio.tvos", category: "MDBList")

    /// Ratings only. One title's scores do not change between two screens of one session, and the
    /// ratings row is drawn on every detail screen and every focused poster.
    private var ratingsCache: [String: MDBListRatings] = [:]

    // MARK: - Wire shapes

    struct DeviceCode: Sendable {
        let deviceCode: String
        let userCode: String
        /// Where the viewer types the code. Shown on the television and encoded into the QR.
        let verificationURL: String
        /// The same page with the code already filled in, when MDBList supplies one.
        let verificationURLComplete: String
        let expiresIn: Int
        let interval: Int
    }

    struct Tokens: Sendable {
        let accessToken: String
        let refreshToken: String
        /// Seconds from issue. A viewer with no refresh token must reconnect when it expires.
        let expiresIn: Int
    }

    /// One of the viewer's own lists, plus the watchlist, which MDBList addresses separately.
    struct List: Sendable, Identifiable, Hashable {
        /// `nil` for the watchlist — it has no id because there is only one.
        let listId: Int?
        let name: String
        let isPrivate: Bool
        let mediaType: String?

        var id: String { listId.map { "mdblist:list:\($0)" } ?? Self.watchlistKey }
        static let watchlistKey = "mdblist:watchlist"
        var isWatchlist: Bool { listId == nil }

        /// The one list every account has, for writes that do not go through a list the viewer
        /// picked. Its name is only used where a name is drawn, and those paths read the fetched
        /// list rather than this.
        static let watchlist = List(listId: nil, name: "Watchlist", isPrivate: true, mediaType: nil)

        /// `/watchlist/items` or `/lists/{id}/items`.
        var itemsPath: String {
            listId.map { "/lists/\($0)/items" } ?? "/watchlist/items"
        }
    }

    struct ListContents: Sendable, Identifiable {
        let list: List
        let items: [MetaPreview]
        var id: String { list.id }
    }

    /// A resume point. MDBList reports progress as a percentage rather than a position, so the
    /// seconds are derived from the runtime it sends alongside — and without a runtime there is no
    /// position to resume to, which is why it is optional.
    struct PlaybackEntry: Sendable {
        let contentId: String
        let contentType: ContentType
        let season: Int?
        let episode: Int?
        let progressPercent: Double
        let runtimeMinutes: Int?
        let updatedAt: Date?
        /// MDBList's own row id, needed to delete the resume point.
        let playbackId: Int?
        var title: String? = nil
    }

    struct WatchedEntry: Sendable {
        let contentId: String
        let contentType: ContentType
        let season: Int?
        let episode: Int?
        let watchedAt: Date?
        var title: String? = nil
    }

    enum ScrobbleAction: String, Sendable { case start, pause, stop }

    /// Upstream's `MdbListItemType`, reduced to the two an addon can open.
    private static func itemType(_ type: ContentType) -> String {
        type == .movie ? "movie" : "show"
    }

    // MARK: - Ids

    /// Which of the three statements about a row's type to believe, or none.
    ///
    /// Order matters and is not arbitrary: the row's own field is the most specific, the group key
    /// it arrived under is MDBList saying the same thing about a batch, and the list's declared
    /// type is a property of the list rather than of this row. `nil` is a real answer — see
    /// `preview(from:declaredType:list:)`.
    static func resolvedType(row: String?, group: String?, list: String?) -> ContentType? {
        let declared = row?.nilIfBlank?.lowercased()
            ?? group?.nilIfBlank?.lowercased()
            ?? list?.nilIfBlank?.lowercased()
        guard let declared else { return nil }
        return declared == "movie" ? .movie : .series
    }

    /// The ids MDBList answers with, flattened, and the Stremio id chosen from them.
    ///
    /// Same preference order as everywhere else in the app — IMDb first because almost every
    /// addon declares `tt` — and reusing `SimklClient.canonicalContentId` was tempting and wrong:
    /// MDBList publishes a `trakt` id that Simkl never does, and its own `mdblist` id resolves
    /// nowhere at all, so it must never become a content id.
    static func contentId(from ids: [String: String]) -> String? {
        if let imdb = ids["imdb"]?.nilIfBlank { return imdb }
        for key in ["tmdb", "tvdb", "trakt"] {
            if let value = ids[key]?.nilIfBlank { return "\(key):\(value)" }
        }
        return nil
    }

    private struct FlexibleValue: Decodable, Sendable {
        let text: String?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) { text = value.nilIfBlank; return }
            if let value = try? container.decode(Int64.self) { text = String(value); return }
            if let value = try? container.decode(Double.self) {
                if let integer = Int64(exactly: value) { text = String(integer) }
                else { text = String(value) }
                return
            }
            text = nil
        }
    }

    private struct IdsPayload: Decodable, Sendable {
        let imdb: FlexibleValue?
        let tmdb: FlexibleValue?
        let tvdb: FlexibleValue?
        let trakt: FlexibleValue?
        let imdbid: FlexibleValue?
        let tmdbid: FlexibleValue?
        let tvdbid: FlexibleValue?
        let traktid: FlexibleValue?

        var flattened: [String: String] {
            var out: [String: String] = [:]
            if let value = imdb?.text ?? imdbid?.text { out["imdb"] = value }
            if let value = tmdb?.text ?? tmdbid?.text { out["tmdb"] = value }
            if let value = tvdb?.text ?? tvdbid?.text { out["tvdb"] = value }
            if let value = trakt?.text ?? traktid?.text { out["trakt"] = value }
            return out
        }
    }

    /// One row of a list. MDBList spells the same field several ways depending on which endpoint
    /// answered — `ids.imdb` on the sync routes, a flat `imdb_id` on the list routes — so both are
    /// read rather than one being assumed.
    private struct ListEntry: Decodable, Sendable {
        let title: String?
        let year: Int?
        let poster: String?
        let backdrop: String?
        let mediatype: String?
        let media_type: String?
        let ids: IdsPayload?
        let imdb_id: String?
        let tmdb_id: FlexibleValue?
        let tvdb_id: FlexibleValue?
        let description: String?
        let genres: [String]?

        var flattenedIds: [String: String] {
            var out = ids?.flattened ?? [:]
            if out["imdb"] == nil, let value = imdb_id?.nilIfBlank { out["imdb"] = value }
            if out["tmdb"] == nil, let value = tmdb_id?.text { out["tmdb"] = value }
            if out["tvdb"] == nil, let value = tvdb_id?.text { out["tvdb"] = value }
            return out
        }
    }

    // MARK: - Requests

    private func headers(token: String?) -> [String: String] {
        var headers = ["Accept": "application/json"]
        if let token, !token.isEmpty { headers["Authorization"] = "Bearer \(token)" }
        return headers
    }

    fileprivate func get<T: Decodable>(
        _ path: String, query: [String: String] = [:], token: String, as type: T.Type
    ) async throws -> T {
        var components = URLComponents(string: base + path)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url?.absoluteString else {
            throw StremioError.invalidURL(base + path)
        }
        return try await IntegrationHTTP.get(url, headers: headers(token: token), as: type)
    }

    // MARK: - Device authorisation

    /// MDBList's Device Code App flow uses the "write" scope for full account access,
    /// including reads. Match the documented request exactly.
    nonisolated static func deviceAuthorizationFields(clientId: String) -> [String: String] {
        ["client_id": clientId.trimmingCharacters(in: .whitespacesAndNewlines), "scope": "write"]
    }

    nonisolated static func deviceTokenFields(deviceCode: String, clientId: String) -> [String: String] {
        [
            "client_id": clientId.trimmingCharacters(in: .whitespacesAndNewlines),
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "device_code": deviceCode
        ]
    }
    func startDeviceAuth(clientId: String) async throws -> DeviceCode {
        struct Response: Decodable {
            let device_code: String?
            let user_code: String?
            let verification_uri: String?
            let verification_uri_complete: String?
            let expires_in: Int?
            let interval: Int?
        }
        let (status, data) = try await IntegrationHTTP.postForm(
            "\(base)/oauth/device-authorization/",
            fields: Self.deviceAuthorizationFields(clientId: clientId)
        )
        guard (200..<300).contains(status) else {
            switch Self.devicePollResult(status: status, data: data) {
            case .failed(let failure): throw failure
            default: throw DeviceAuthFailure.http(status)
            }
        }
        guard let payload = try? JSONDecoder().decode(Response.self, from: data),
              let deviceCode = payload.device_code?.nilIfBlank,
              let userCode = payload.user_code?.nilIfBlank,
              let verification = Self.verificationURL(payload.verification_uri)
        else { throw DeviceAuthFailure.invalidDeviceResponse }

        let complete = Self.verificationURL(payload.verification_uri_complete)
            ?? "\(verification)?user_code=\(userCode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? userCode)"
        return DeviceCode(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: verification,
            verificationURLComplete: complete,
            expiresIn: payload.expires_in ?? 300,
            interval: min(max(payload.interval ?? 5, 1), 3_600)
        )
    }

    /// Only an `https` URL on mdblist.com, and never one carrying credentials.
    ///
    /// Upstream checks the same four things. It is worth keeping because this string is put on
    /// screen as a QR code for someone to scan on their phone: a redirect host substituted into a
    /// response would be a scannable link to somewhere else entirely.
    static func verificationURL(_ value: String?) -> String? {
        guard let value = value?.nilIfBlank,
              let components = URLComponents(string: value),
              components.scheme == "https",
              components.host == "mdblist.com",
              components.user == nil, components.password == nil
        else { return nil }
        return components.url?.absoluteString
    }

    /// A genuine expiry, a denied request, and a rejected OAuth client need different advice.
    enum DeviceAuthFailure: LocalizedError, Equatable, Sendable {
        case expired, denied, invalidClient, invalidScope, invalidGrant, unsupportedGrant
        case invalidTokenResponse, invalidDeviceResponse
        case http(Int)
        case unreachable

        var errorDescription: String? {
            switch self {
            case .expired: return "MDBList reports that the pairing code expired. Try a fresh code."
            case .denied: return "MDBList authorization was declined."
            case .invalidClient: return "MDBList rejected the client ID. Use the Client ID of a Device Code App registered at mdblist.com/developer/."
            case .invalidScope: return "MDBList rejected the requested write scope, which is needed for watch synchronization."
            case .invalidGrant: return "MDBList rejected this device code. Confirm the same client ID is being used and request a new code."
            case .unsupportedGrant: return "MDBList rejected device-code authorization. Check that the application is registered as a Device Code App."
            case .invalidDeviceResponse: return "MDBList returned an incomplete pairing response. Try again."
            case .invalidTokenResponse: return "MDBList approved the request but returned an incomplete token or insufficient write permissions."
            case .http(let status): return "MDBList sign-in failed (HTTP \(status))."
            case .unreachable: return "Unable to reach MDBList during pairing. Check your connection and try again."
            }
        }
    }

    enum DevicePollResult: Sendable {
        case authorized(Tokens)
        case pending
        case backOff
        case retry
        case failed(DeviceAuthFailure)
    }

    nonisolated static func devicePollResult(status: Int, data: Data) -> DevicePollResult {
        let error = errorCode(in: data)?.lowercased()
        if error == "slow_down" || status == 429 { return .backOff }
        if error == "authorization_pending" { return .pending }
        if (200..<300).contains(status) {
            guard let tokens = tokens(from: data) else { return .failed(.invalidTokenResponse) }
            return .authorized(tokens)
        }
        if (500..<600).contains(status) || status == 0 { return .retry }
        switch error {
        case "expired_token", "device_code_expired": return .failed(.expired)
        case "access_denied", "authorization_declined": return .failed(.denied)
        case "invalid_client", "unauthorized_client", "invalid_client_id": return .failed(.invalidClient)
        case "invalid_scope": return .failed(.invalidScope)
        case "invalid_grant", "invalid_device_code": return .failed(.invalidGrant)
        case "unsupported_grant_type": return .failed(.unsupportedGrant)
        default: return .failed(.http(status))
        }
    }

    /// The authorization request supplies scopes. Per RFC 8628, the token request sends the
    /// issued device code, grant type and public client identifier, without changing the grant.
    func pollForToken(
        deviceCode: String, clientId: String, interval: Int, expiresIn: Int
    ) async throws -> Tokens {
        let deadline = Date().addingTimeInterval(TimeInterval(max(0, expiresIn)))
        var wait = min(max(interval, 1), 3_600)
        var networkUnavailable = false
        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            try await Task.sleep(for: .seconds(min(Double(wait), max(0, remaining))))
            try Task.checkCancellation()
            guard Date() < deadline else { break }

            let response: (status: Int, data: Data)
            do {
                response = try await IntegrationHTTP.postForm(
                    "\(base)/oauth/token/",
                    fields: Self.deviceTokenFields(deviceCode: deviceCode, clientId: clientId)
                )
            } catch {
                try Task.checkCancellation()
                networkUnavailable = true
                wait = min(wait + 5, 3_600)
                continue
            }
            try Task.checkCancellation()
            switch Self.devicePollResult(status: response.status, data: response.data) {
            case .authorized(let tokens): return tokens
            case .pending: networkUnavailable = false
            case .backOff:
                networkUnavailable = false
                wait = min(wait + 5, 3_600)
            case .retry:
                networkUnavailable = true
                wait = min(wait + 5, 3_600)
            case .failed(let error): throw error
            }
        }
        throw networkUnavailable ? DeviceAuthFailure.unreachable : DeviceAuthFailure.expired
    }

    /// What a refresh attempt established. Only `.rejected` means the session is over: a timeout,
    /// a cancelled task or a 5xx says nothing about the refresh token, and treating them as a
    /// refusal signed viewers out whenever a scrobble was cancelled mid-refresh.
    enum RefreshOutcome {
        case renewed(Tokens)
        case rejected
        case unavailable
    }

    func refresh(refreshToken: String, clientId: String) async -> RefreshOutcome {
        guard let (status, data) = try? await IntegrationHTTP.postForm(
            "\(base)/oauth/token/",
            fields: [
                "client_id": clientId,
                "grant_type": "refresh_token",
                "refresh_token": refreshToken
            ]
        ) else { return .unavailable }
        return Self.refreshOutcome(status: status, data: data, refreshToken: refreshToken)
    }

    /// Pure, so the classification can be tested against literal responses.
    nonisolated static func refreshOutcome(status: Int, data: Data, refreshToken: String) -> RefreshOutcome {
        if (200..<300).contains(status) {
            // MDBList may answer a refresh without reissuing the refresh token, in which case the
            // one just used is still the current one. Losing it here would sign the viewer out
            // silently at the next expiry.
            guard let tokens = tokens(from: data, fallbackRefreshToken: refreshToken) else { return .unavailable }
            return .renewed(tokens)
        }
        if [400, 401, 403].contains(status) || errorCode(in: data) == "invalid_grant" { return .rejected }
        return .unavailable
    }

    /// `POST /oauth/revoke_token/`. Best effort: the local session is cleared either way, and a
    /// viewer who has signed out must not be left signed in because the network was down.
    func revoke(refreshToken: String, clientId: String) async {
        _ = try? await IntegrationHTTP.postForm(
            "\(base)/oauth/revoke_token/",
            fields: [
                "client_id": clientId,
                "token": refreshToken,
                "token_type_hint": "refresh_token"
            ]
        )
    }

    static func tokens(from data: Data, fallbackRefreshToken: String? = nil) -> Tokens? {
        struct Scopes: Decodable {
            let values: [String]
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    values = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
                } else {
                    values = try container.decode([String].self)
                }
            }
        }
        struct Lifetime: Decodable {
            let seconds: Int
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let number = try? container.decode(Int.self), number > 0 { seconds = number }
                else if let text = try? container.decode(String.self), let number = Int(text), number > 0 { seconds = number }
                else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid token lifetime") }
            }
        }
        struct Response: Decodable {
            let access_token: String?
            let refresh_token: String?
            let token_type: String?
            let scope: Scopes?
            let expires_in: Lifetime?
        }
        guard let payload = try? JSONDecoder().decode(Response.self, from: data),
              let access = payload.access_token?.nilIfBlank
        else { return nil }
        if let type = payload.token_type, type.caseInsensitiveCompare("Bearer") != .orderedSame {
            return nil
        }
        // Reject explicitly read-only receipts. An omitted scope means the issued scope is the
        // requested grant. Accept either the OAuth space-separated string or a list of scopes.
        if let scope = payload.scope,
           !scope.values.map({ $0.lowercased() }).contains("write") {
            return nil
        }
        // Some public-client grants do not include a refresh token. The access token remains
        // usable until expiry; MDBListSession will require a reconnect rather than pretending
        // to renew it. On a refresh, preserve the previously issued refresh token if omitted.
        let refresh = payload.refresh_token?.nilIfBlank ?? fallbackRefreshToken?.nilIfBlank ?? ""
        return Tokens(accessToken: access, refreshToken: refresh, expiresIn: payload.expires_in?.seconds ?? 3_600)
    }

    static func errorCode(in data: Data) -> String? {
        struct Payload: Decodable { let error: String? }
        return (try? JSONDecoder().decode(Payload.self, from: data))?.error?.nilIfBlank
    }

    func username(token: String) async -> String? {
        struct Response: Decodable { let username: String?; let name: String? }
        let payload = try? await get("/user", token: token, as: Response.self)
        return payload?.username?.nilIfBlank ?? payload?.name?.nilIfBlank
    }

    // MARK: - Lists

    /// `GET /lists/user`. The watchlist is prepended rather than returned by MDBList: it lives at
    /// its own path and has no id, but to the viewer it is the first list.
    func lists(token: String) async -> [List] {
        struct Payload: Decodable {
            let id: Int?
            let name: String?
            let `private`: Bool?
            let mediatype: String?
            let media_type: String?
        }
        let watchlist = List(
            listId: nil,
            name: L10n.text("library.mdblist_watchlist", fallback: "Watchlist"),
            isPrivate: true,
            mediaType: nil
        )
        guard let payload = try? await get(
            "/lists/user", query: ["unified": "false", "sort": "ranked"],
            token: token, as: [Payload].self
        ) else { return [watchlist] }

        return [watchlist] + payload.compactMap { entry in
            guard let id = entry.id, id > 0, let name = entry.name?.nilIfBlank else { return nil }
            return List(
                listId: id,
                name: name,
                isPrivate: entry.private ?? false,
                mediaType: (entry.mediatype ?? entry.media_type)?.nilIfBlank?.lowercased()
            )
        }
    }

    /// The contents of one list, paged to the end.
    ///
    /// MDBList returns a list's items under `movies` and `shows` keys when `unified=false` and as
    /// one array when `unified=true`; both shapes are decoded, because the watchlist and the
    /// static lists do not agree on which they use.
    func items(in list: List, token: String) async -> [MetaPreview] {
        struct Page: Decodable {
            let movies: [ListEntry]?
            let shows: [ListEntry]?
            let items: [ListEntry]?
            let next_cursor: String?
            let nextCursor: String?

            /// Each row with the type MDBList stated for it, which for the grouped shape is the
            /// *key it arrived under* and nothing on the row itself.
            ///
            /// Merging the two groups and reading `mediatype` off each row was the first version
            /// of this and it dropped the entire watchlist: `unified=false` answers
            /// `{movies: […], shows: […]}` with no per-row type, so every row looked untyped.
            var typed: [(entry: ListEntry, declared: String?)] {
                (items ?? []).map { ($0, nil) }
                    + (movies ?? []).map { ($0, "movie") }
                    + (shows ?? []).map { ($0, "show") }
            }
            var cursor: String? { (next_cursor ?? nextCursor)?.nilIfBlank }
        }

        var query = [
            "limit": "1000",
            "sort": "rank",
            "order": "asc",
            "unified": "true",
            "append_to_response": "poster,description,genres"
        ]
        var collected: [MetaPreview] = []
        var seen = Set<String>()
        var visitedCursors = Set<String>()

        // Bounded rather than `while true`: a service that keeps handing back a cursor would
        // otherwise page for as long as the screen is open.
        for _ in 0..<Self.maximumPages {
            // Either shape: a bare array when the endpoint does not paginate, an object when it
            // does. Trying the array first costs one failed decode on the paging path.
            let entries: [(entry: ListEntry, declared: String?)]
            var cursor: String?
            if let page = try? await get(
                list.itemsPath, query: query, token: token, as: Page.self
            ) {
                entries = page.typed
                cursor = page.cursor
            } else if let array = try? await get(
                list.itemsPath, query: query, token: token, as: [ListEntry].self
            ) {
                entries = array.map { ($0, nil) }
            } else {
                break
            }

            for (entry, declared) in entries {
                guard let preview = Self.preview(from: entry, declaredType: declared, list: list)
                else { continue }
                guard seen.insert(preview.rowKey).inserted else { continue }
                collected.append(preview)
            }
            guard let cursor, visitedCursors.insert(cursor).inserted else { break }
            query["cursor"] = cursor
        }
        return collected
    }

    /// Upstream's `repeat(1_000)`, kept as a named bound.
    static let maximumPages = 1_000

    /// A list row as the rails draw it.
    ///
    /// Three places the type can come from, in descending order of how much MDBList meant it: the
    /// row's own `mediatype`, the group key it arrived under, and the list's declared type — a
    /// single-type static list being a statement about everything in it. A row with none of the
    /// three is dropped rather than guessed at, because opening a series as a film asks the wrong
    /// addon and finds nothing.
    private static func preview(
        from entry: ListEntry, declaredType: String?, list: List
    ) -> MetaPreview? {
        guard let name = entry.title?.nilIfBlank,
              let id = contentId(from: entry.flattenedIds)
        else { return nil }
        guard let type = resolvedType(
            row: entry.mediatype ?? entry.media_type, group: declaredType, list: list.mediaType
        ) else { return nil }
        return MetaPreview(
            id: id,
            type: type,
            rawType: type.apiString(),
            name: name,
            poster: entry.poster?.nilIfBlank,
            background: entry.backdrop?.nilIfBlank ?? entry.poster?.nilIfBlank,
            description: entry.description?.nilIfBlank,
            releaseInfo: entry.year.map(String.init),
            genres: entry.genres ?? [],
            imdbId: entry.flattenedIds["imdb"]
        )
    }

    // MARK: - Watched and resume points

    enum SyncEndpoint: String, Sendable {
        case history = "watched history"
        case playback = "resume points"

        var path: String {
            switch self {
            case .history: return "/sync/watched"
            case .playback: return "/sync/playback"
            }
        }
    }

    enum SyncFailure: LocalizedError, Sendable {
        case http(SyncEndpoint, Int)
        case response(SyncEndpoint)
        case network(SyncEndpoint)
        case pagination(SyncEndpoint)

        var isUnauthorized: Bool {
            if case .http(_, 401) = self { return true }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .http(let endpoint, let code):
                let advice: String
                switch code {
                case 401: advice = "account token rejected; reconnect if needed"
                case 403: advice = "access not permitted"
                case 429: advice = "rate limit reached; retry later"
                case 500...599: advice = "MDBList server error; retry later"
                default: advice = "request rejected"
                }
                return "\(endpoint.rawValue): HTTP \(code) (\(advice))"
            case .response(let endpoint):
                return "\(endpoint.rawValue): unexpected response format"
            case .network(let endpoint):
                return "\(endpoint.rawValue): connection failed"
            case .pagination(let endpoint):
                return "\(endpoint.rawValue): pagination did not complete"
            }
        }
    }

    /// Fetch directly for sync so HTTP failures, decoding errors and pagination headers are
    /// distinguishable. Never display or log the bearer token or remote response body.
    private func syncPage<T: Decodable>(
        _ endpoint: SyncEndpoint, query: [String: String] = [:], token: String, as type: T.Type
    ) async throws -> (value: T, nextCursor: String?) {
        var components = URLComponents(string: base + endpoint.path)
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            if let encoded = components?.percentEncodedQuery {
                components?.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
            }
        }
        guard let url = components?.url else { throw SyncFailure.response(endpoint) }
        var request = URLRequest(url: url)
        for (key, value) in headers(token: token) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await IntegrationHTTP.session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw SyncFailure.network(endpoint)
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw SyncFailure.network(endpoint) }
        guard (200..<300).contains(http.statusCode) else {
            throw SyncFailure.http(endpoint, http.statusCode)
        }
        do {
            return (try JSONDecoder().decode(T.self, from: data),
                    http.value(forHTTPHeaderField: "X-Next-Cursor")?.nilIfBlank)
        } catch {
            throw SyncFailure.response(endpoint)
        }
    }

    /// Some rows use nullable or differing number representations. Decode each independently:
    /// a single malformed item must not discard hundreds of otherwise valid watched entries.
    private struct SyncRows<Row: Decodable>: Decodable {
        let rows: [Row]

        init(from decoder: Decoder) throws {
            var array = try decoder.unkeyedContainer()
            var result: [Row] = []
            var count = 0
            while !array.isAtEnd {
                let row = try array.superDecoder()
                count += 1
                if let value = try? Row(from: row) { result.append(value) }
            }
            guard count == 0 || !result.isEmpty else { throw URLError(.cannotParseResponse) }
            rows = result
        }
    }

    /// Decode both the documented nested episode response and older flat responses.
    private struct PlaybackWireEntry: Decodable {
        struct Media: Decodable {
            struct Season: Decodable {
                let number: FlexibleValue?
                let episode: Episode?
            }
            let ids: IdsPayload?
            let runtime: FlexibleValue?
            let title: String?
            let name: String?
            let season: Season?
        }
        struct Episode: Decodable {
            let season: Int?
            let number: Int?
            let runtime: Int?
            private enum CodingKeys: String, CodingKey { case season, number, runtime }
            init(from decoder: Decoder) throws {
                if let value = try? FlexibleValue(from: decoder), let numberValue = value.text.flatMap(Int.init) {
                    season = nil; number = numberValue; runtime = nil
                } else {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    season = (try? c.decode(FlexibleValue.self, forKey: .season))?.text.flatMap(Int.init)
                    number = (try? c.decode(FlexibleValue.self, forKey: .number))?.text.flatMap(Int.init)
                    runtime = (try? c.decode(FlexibleValue.self, forKey: .runtime))?.text.flatMap(Int.init)
                }
            }
        }
        let id: FlexibleValue?
        let type: String?
        let progress: FlexibleValue?
        let progress_at_update: FlexibleValue?
        let updated_at: String?
        let paused_at: String?
        let updated_at_ts: FlexibleValue?
        let season: FlexibleValue?
        let episode: Episode?
        let runtime: FlexibleValue?
        let ids: IdsPayload?
        let movie: Media?
        let show: Media?

        var mapped: PlaybackEntry? {
            guard let contentId = MDBListClient.contentId(from: (movie?.ids ?? show?.ids ?? ids)?.flattened ?? [:]),
                  let progress = (progress?.text ?? progress_at_update?.text).flatMap(Double.init),
                  progress.isFinite else { return nil }
            let isMovie = type?.lowercased() == "movie" || movie != nil
            let resolvedSeason = episode?.season ?? season?.text.flatMap(Int.init)
                ?? show?.season?.number?.text.flatMap(Int.init)
            let number = episode?.number ?? show?.season?.episode?.number
            guard isMovie || (resolvedSeason != nil && number != nil) else { return nil }
            let minutes = runtime?.text.flatMap(Int.init)
            let timestamp = MDBListClient.date(paused_at ?? updated_at)
                ?? updated_at_ts?.text.flatMap(Double.init).flatMap { value in
                    value.isFinite && value > 0
                        ? Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value) : nil
                }
            return PlaybackEntry(
                contentId: contentId, contentType: isMovie ? .movie : .series,
                season: isMovie ? nil : resolvedSeason, episode: isMovie ? nil : number,
                progressPercent: min(100, max(0, progress)),
                runtimeMinutes: isMovie ? (minutes ?? movie?.runtime?.text.flatMap(Int.init))
                    : (episode?.runtime ?? show?.season?.episode?.runtime ?? minutes),
                updatedAt: timestamp, playbackId: id?.text.flatMap(Int.init),
                title: isMovie ? (movie?.title ?? movie?.name) : (show?.title ?? show?.name)
            )
        }
    }

    private struct PlaybackWirePage: Decodable {
        let items: SyncRows<PlaybackWireEntry>?
        let playback: SyncRows<PlaybackWireEntry>?
    }

    private struct PlaybackResponse: Decodable {
        let entries: [PlaybackWireEntry]
        init(from decoder: Decoder) throws {
            if let rows = try? SyncRows<PlaybackWireEntry>(from: decoder) {
                entries = rows.rows
            } else {
                let page = try PlaybackWirePage(from: decoder)
                guard let rows = page.items ?? page.playback else { throw URLError(.cannotParseResponse) }
                entries = rows.rows
            }
        }
    }

    nonisolated static func decodePlayback(_ data: Data) throws -> [PlaybackEntry] {
        try JSONDecoder().decode(PlaybackResponse.self, from: data).entries.compactMap(\.mapped)
    }

    func fetchPlayback(token: String) async throws -> [PlaybackEntry] {
        let response = try await syncPage(.playback, token: token, as: PlaybackResponse.self)
        return response.value.entries.compactMap(\.mapped)
    }

    func playback(token: String) async -> [PlaybackEntry] {
        (try? await fetchPlayback(token: token)) ?? []
    }

    /// `DELETE /sync/playback/{id}`, the same spelling Trakt and Simkl use.
    func deletePlayback(id: Int, token: String) async -> Bool {
        (try? await IntegrationHTTP.delete(
            "\(base)/sync/playback/\(id)", headers: headers(token: token)
        )) != nil
    }

    // Built once: this runs for every row of every playback and watched listing.
    // `ISO8601DateFormatter` is thread-safe.
    private static let fractionalDate: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plainDate = ISO8601DateFormatter()

    static func date(_ value: String?) -> Date? {
        guard let value = value?.nilIfBlank else { return nil }
        return fractionalDate.date(from: value) ?? plainDate.date(from: value)
    }
}

// MARK: - Watched marks, writes and the scrobble

extension MDBListClient {
    /// MDBList returns movie and episode groups, not a flat history array.
    /// A show/season row does not establish which individual episodes have been watched.
    private struct WatchedWirePage: Decodable {
        struct Media: Decodable {
            let ids: IdsPayload?
            let title: String?
            let name: String?
        }
        struct Episode: Decodable {
            let season: FlexibleValue?
            let number: FlexibleValue?
            let show: Media?
        }
        struct Entry: Decodable {
            let last_watched_at: String?
            let watched_at: String?
            let movie: Media?
            let episode: Episode?
            let show: Media?
        }
        struct Pagination: Decodable {
            let offset: FlexibleValue?
            let limit: FlexibleValue?
            let has_more: Bool?
            let next_cursor: String?
        }
        let movies: SyncRows<Entry>?
        let episodes: SyncRows<Entry>?
        let shows: SyncRows<Entry>?
        let seasons: SyncRows<Entry>?
        let pagination: Pagination?
        // A page with only series/season summaries is valid, but it never proves that
        // any particular episode was watched. Do not turn summary rows into watched marks.
        var isRecognized: Bool { movies != nil || episodes != nil || shows != nil || seasons != nil }
        var entries: [WatchedEntry] {
            let films = (movies?.rows ?? []).compactMap { row -> WatchedEntry? in
                guard let id = MDBListClient.contentId(from: row.movie?.ids?.flattened ?? [:]),
                      let date = MDBListClient.date(row.last_watched_at ?? row.watched_at) else { return nil }
                return WatchedEntry(contentId: id, contentType: .movie, season: nil, episode: nil,
                                    watchedAt: date, title: row.movie?.title ?? row.movie?.name)
            }
            let episodeEntries = (episodes?.rows ?? []).compactMap { row -> WatchedEntry? in
                guard let e = row.episode, let season = e.season?.text.flatMap(Int.init),
                      let number = e.number?.text.flatMap(Int.init),
                      let id = MDBListClient.contentId(from: (e.show?.ids ?? row.show?.ids)?.flattened ?? [:]),
                      let date = MDBListClient.date(row.last_watched_at ?? row.watched_at) else { return nil }
                return WatchedEntry(contentId: id, contentType: .series, season: season, episode: number,
                                    watchedAt: date, title: e.show?.title ?? row.show?.title ?? e.show?.name ?? row.show?.name)
            }
            return films + episodeEntries
        }
    }

    nonisolated static func decodeWatchedHistory(_ data: Data) throws -> [WatchedEntry] {
        let page = try JSONDecoder().decode(WatchedWirePage.self, from: data)
        guard page.isRecognized else { throw URLError(.cannotParseResponse) }
        return page.entries
    }

    /// Follow the current cursor-based API, with backward compatibility for offset pages.
    /// Keep cursors opaque and reject repetition rather than repeatedly fetching the same page.
    nonisolated static func nextHistoryQuery(
        paginationData: Data, headerCursor: String? = nil, previous: [String: String]
    ) throws -> [String: String]? {
        let page = try JSONDecoder().decode(WatchedWirePage.self, from: paginationData)
        return try historyContinuation(page, headerCursor: headerCursor, previous: previous)
    }

    private nonisolated static func historyContinuation(
        _ page: WatchedWirePage, headerCursor: String?, previous: [String: String]
    ) throws -> [String: String]? {
        let limit = previous["limit"] ?? "1000"
        if let next = page.pagination?.next_cursor?.nilIfBlank ?? headerCursor?.nilIfBlank {
            guard next != previous["cursor"] else { throw SyncFailure.pagination(.history) }
            return ["cursor": next, "limit": limit]
        }
        guard page.pagination?.has_more == true else { return nil }
        // Only fall back to offset when the server explicitly supplied old pagination fields.
        // Do not restart cursor pagination at zero after a cursor has been consumed.
        let offset = page.pagination?.offset?.text.flatMap(Int.init) ?? previous["offset"].flatMap(Int.init) ?? 0
        guard previous["cursor"] == nil,
              let count = page.pagination?.limit?.text.flatMap(Int.init) ?? Int(limit),
              offset >= 0, count > 0, offset <= Int.max - count
        else { throw SyncFailure.pagination(.history) }
        let next = offset + count
        guard next > (previous["offset"].flatMap(Int.init) ?? 0) else { throw SyncFailure.pagination(.history) }
        return ["offset": String(next), "limit": limit]
    }

    func fetchWatchedHistory(token: String) async throws -> [WatchedEntry] {
        var query = ["limit": "1000"]
        var out: [WatchedEntry] = []
        var visited = Set<String>()
        for _ in 0..<200 {
            try Task.checkCancellation()
            let response = try await syncPage(.history, query: query, token: token, as: WatchedWirePage.self)
            let page = response.value
            guard page.isRecognized else { throw SyncFailure.response(.history) }
            out.append(contentsOf: page.entries)
            guard let next = try Self.historyContinuation(page, headerCursor: response.nextCursor, previous: query)
            else { return out }
            let identity = next["cursor"].map { "cursor:\($0)" } ?? "offset:\(next["offset"] ?? "")"
            guard visited.insert(identity).inserted else { throw SyncFailure.pagination(.history) }
            query = next
        }
        throw SyncFailure.pagination(.history)
    }

    struct SyncSnapshot: Sendable {
        let playback: Result<[PlaybackEntry], SyncFailure>
        let history: Result<[WatchedEntry], SyncFailure>

        var bothUnauthorized: Bool {
            guard case .failure(let playbackError) = playback,
                  case .failure(let historyError) = history else { return false }
            return playbackError.isUnauthorized && historyError.isUnauthorized
        }
    }

    private func syncPlaybackResult(token: String) async -> Result<[PlaybackEntry], SyncFailure> {
        do { return .success(try await fetchPlayback(token: token)) }
        catch let failure as SyncFailure { return .failure(failure) }
        catch { return .failure(.network(.playback)) }
    }

    private func syncHistoryResult(token: String) async -> Result<[WatchedEntry], SyncFailure> {
        do { return .success(try await fetchWatchedHistory(token: token)) }
        catch let failure as SyncFailure { return .failure(failure) }
        catch { return .failure(.network(.history)) }
    }

    func syncSnapshot(token: String) async -> SyncSnapshot {
        async let playback = syncPlaybackResult(token: token)
        async let history = syncHistoryResult(token: token)
        return await SyncSnapshot(playback: playback, history: history)
    }

    func watched(token: String) async -> [WatchedEntry] {
        (try? await fetchWatchedHistory(token: token)) ?? []
    }

    // MARK: Membership

    /// Adds or removes one title from the watchlist or a static list.
    ///
    /// `POST …/items/add` and `…/items/remove`, which is the shape upstream's writer uses. The
    /// return value is whether MDBList accepted it, because the caller has to be able to say
    /// "saved on this Apple TV only" — see `TrackingWriteService`.
    func setMembership(
        inList list: List,
        contentId: String,
        contentType: ContentType,
        imdbId: String?,
        isMember: Bool,
        token: String
    ) async -> Bool {
        guard let ids = Self.requestIds(contentId: contentId, imdbId: imdbId) else { return false }
        let group = contentType == .movie ? "movies" : "shows"
        let body: [String: [[String: AnyJSON]]] = [group: [ids]]
        return await post(
            "\(list.itemsPath)/\(isMember ? "add" : "remove")", body: body, token: token
        )
    }

    /// The watched API expects a nested ids object and the /sync/watched routes.
    nonisolated static func watchedPayload(contentId: String, contentType: ContentType, imdbId: String?,
                                            season: Int?, episode: Int?, isWatched: Bool, watchedAt: Date)
        -> [String: [[String: AnyJSON]]]? {
        guard let ids = requestIds(contentId: contentId, imdbId: imdbId) else { return nil }
        let stamp = ISO8601DateFormatter().string(from: watchedAt)
        var item: [String: AnyJSON] = ["ids": .object(ids)]
        if contentType == .series {
            if let season, let episode {
                var ep: [String: AnyJSON] = ["number": .number(Double(episode))]
                if isWatched { ep["watched_at"] = .string(stamp) }
                item["seasons"] = .array([.object([
                    "number": .number(Double(season)), "episodes": .array([.object(ep)])
                ])])
            } else if season != nil || episode != nil {
                return nil
            } else if isWatched {
                item["watched_at"] = .string(stamp)
            }
            return ["shows": [item]]
        }
        if isWatched { item["watched_at"] = .string(stamp) }
        return ["movies": [item]]
    }

    func setWatched(contentId: String, contentType: ContentType, imdbId: String?,
                    season: Int?, episode: Int?, isWatched: Bool, watchedAt: Date,
                    token: String) async -> Bool {
        guard let body = Self.watchedPayload(contentId: contentId, contentType: contentType,
                                               imdbId: imdbId, season: season, episode: episode,
                                               isWatched: isWatched, watchedAt: watchedAt) else { return false }
        let path = isWatched ? "/sync/watched" : "/sync/watched/remove"
        struct Receipt: Decodable {
            let updated: [String: Int]?
            let removed: [String: Int]?
        }
        do {
            let receipt = try await IntegrationHTTP.post(
                base + path, headers: headers(token: token), json: body, as: Receipt.self)
            return (isWatched ? receipt.updated : receipt.removed)?.values.contains(where: { $0 > 0 }) == true
        } catch {
            log.error("MDBList watched update failed.")
            return false
        }
    }

    // MARK: Scrobble

    /// `POST /v2/scrobble/{start|pause|stop}`, since 1.2.0-beta.9 (5192f243). MDBList kept the
    /// old `/scrobble` paths on their previous behaviour and moved the Trakt- and Simkl-like one
    /// to v2, where a pause never records a watch and a repeated stop answers 409. Every call
    /// carries `app_name` and `app_version`. `/scrobble/clear` has no v2 and stays as it was.
    ///
    /// A 409 on a stop is the watch already recorded. Upstream applies it as a receipt; we apply
    /// no receipt for any answer, so it is only a logged failure here.
    ///
    /// MDBList takes a percentage where Trakt takes one too and Simkl takes seconds; the caller
    /// passes the percentage so the conversion stays where the runtime is known.
    ///
    /// `minProgress` is where MDBList counts the playback as watched, sent as `min_progress` on
    /// every call since 1.2.0-beta.8 (f343c42b3), with Simkl's rules: 50–100, the viewer's
    /// threshold or the credits marker. Without it the account used its own fixed bar.
    func scrobble(
        _ action: ScrobbleAction,
        contentId: String,
        contentType: ContentType,
        imdbId: String?,
        season: Int?,
        episode: Int?,
        progressPercent: Double,
        minProgress: Int? = nil,
        token: String
    ) async -> Bool {
        guard var body = Self.scrobbleBody(
            contentId: contentId, contentType: contentType, imdbId: imdbId,
            season: season, episode: episode
        ) else { return false }
        body["progress"] = .number(min(100, max(0, progressPercent)))
        body["app_name"] = .string(Self.scrobbleAppName)
        body["app_version"] = .string(Self.scrobbleAppVersion)
        return await post(Self.scrobblePath(action, minProgress: minProgress), object: body, token: token)
    }

    /// `MDBLIST_MIN_PROGRESS_QUERY_KEY`, as a query on the action's path.
    nonisolated static func scrobblePath(_ action: ScrobbleAction, minProgress: Int?) -> String {
        guard let minProgress else { return "/v2/scrobble/\(action.rawValue)" }
        return "/v2/scrobble/\(action.rawValue)?min_progress=\(min(100, max(50, minProgress)))"
    }

    /// Upstream's `MDBLIST_SCROBBLE_APP_NAME`, sent as theirs is.
    nonisolated static let scrobbleAppName = "NuvioTV"

    /// Upstream sends `BuildConfig.VERSION_NAME`, or `dev` when blank: this build's version.
    nonisolated static var scrobbleAppVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?.nilIfBlank ?? "dev"
    }

    /// `POST /scrobble/clear`. Removing a title from Continue Watching has to clear the session as
    /// well as the resume point, or the next sync puts the row straight back — the same defect
    /// `delete-playback` fixed for Simkl in 1.0.26.
    func clearScrobble(
        contentId: String,
        contentType: ContentType,
        imdbId: String?,
        season: Int?,
        episode: Int?,
        token: String
    ) async -> Bool {
        guard let body = Self.scrobbleBody(
            contentId: contentId, contentType: contentType, imdbId: imdbId,
            season: season, episode: episode
        ) else { return false }
        return await post("/scrobble/clear", object: body, token: token)
    }

    nonisolated static func scrobbleBody(
        contentId: String, contentType: ContentType, imdbId: String?, season: Int?, episode: Int?
    ) -> [String: AnyJSON]? {
        guard let ids = requestIds(contentId: contentId, imdbId: imdbId) else { return nil }
        if contentType == .series {
            guard let season, let episode else { return nil }
            return ["show": .object(["ids": .object(ids), "season": .object([
                "number": .number(Double(season)), "episode": .object(["number": .number(Double(episode))])
            ])])]
        }
        return ["movie": .object(["ids": .object(ids)])]
    }

    // MARK: Ratings

    /// The aggregated scores, from whichever credential the viewer has.
    ///
    /// Upstream made this change in the same window — *"use connected account for ratings with api
    /// key override"* — and the ordering is the interesting half: **a pasted key wins over a
    /// connected account.** It reads backwards until you see it from the viewer's side. Both work;
    /// the key is the one they went and fetched on purpose, and it is the quota they chose to
    /// spend. Silently preferring the account would make the field they filled in do nothing.
    ///
    /// Before this, connecting an account did not help the ratings row at all: no key meant no
    /// scores, however signed in you were.
    func ratings(
        imdbId: String, contentType: ContentType, apiKey: String, token: String
    ) async -> MDBListRatings? {
        guard let imdbId = imdbId.nilIfBlank, apiKey.nilIfBlank != nil || token.nilIfBlank != nil else { return nil }
        let cacheKey = "\(contentType == .movie ? "movie" : "show")|\(imdbId)"
        if let hit = ratingsCache[cacheKey] { return hit }

        struct Entry: Decodable { let source: String?; let value: Double? }
        struct Response: Decodable { let ratings: [Entry]? }

        var response: Response?
        if let apiKey = apiKey.nilIfBlank {
            response = try? await IntegrationHTTP.get(
                "\(base)/?apikey=\(apiKey)&i=\(imdbId)", as: Response.self
            )
        } else if let token = token.nilIfBlank {
            response = try? await get(
                "/imdb/\(contentType == .movie ? "movie" : "show")/\(imdbId)/",
                token: token, as: Response.self
            )
        }
        guard let response else { return nil }

        let ratings = Self.ratings(from: response.ratings.map { $0.map { ($0.source, $0.value) } } ?? [])
        ratingsCache[cacheKey] = ratings
        return ratings
    }

    func ratings(imdbId: String, apiKey: String) async -> MDBListRatings? {
        await ratings(imdbId: imdbId, contentType: .movie, apiKey: apiKey, token: "")
    }

    /// MDBList publishes its scores as a list of named sources rather than as fields.
    static func ratings(from entries: [(String?, Double?)]) -> MDBListRatings {
        var ratings = MDBListRatings()
        for (source, value) in entries {
            guard let source = source?.lowercased(), let value else { continue }
            switch source {
            case "imdb": ratings.imdb = value
            case "tmdb": ratings.tmdb = value
            case "tomatoes": ratings.tomatoes = value
            case "audience": ratings.audience = value
            case "metacritic": ratings.metacritic = value
            case "trakt": ratings.trakt = value
            case "letterboxd": ratings.letterboxd = value
            case "myanimelist", "mal": ratings.mal = value
            default: break
            }
        }
        return ratings
    }

    // MARK: Plumbing

    /// The ids MDBList will accept for a write.
    ///
    /// A `trakt:` id is deliberately not sent even though MDBList publishes one: it identifies the
    /// title in *Trakt's* database, and sending it as an MDBList address is how a write lands on
    /// whatever MDBList happens to have under that number.
    static func requestIds(contentId: String, imdbId: String?) -> [String: AnyJSON]? {
        if let imdb = imdbId?.nilIfBlank ?? (contentId.hasPrefix("tt") ? contentId : nil) {
            return ["imdb": .string(imdb.split(separator: ":").first.map(String.init) ?? imdb)]
        }
        for prefix in ["tmdb", "tvdb"] where contentId.hasPrefix("\(prefix):") {
            let raw = String(contentId.dropFirst(prefix.count + 1))
            guard let number = Int(raw) else { return nil }
            return [prefix: .number(Double(number))]
        }
        return nil
    }

    private func post(
        _ path: String, body: [String: [[String: AnyJSON]]], token: String
    ) async -> Bool {
        await post(path, encodable: body, token: token)
    }

    private func post(
        _ path: String, object: [String: AnyJSON], token: String
    ) async -> Bool {
        await post(path, encodable: object, token: token)
    }

    private func post(_ path: String, encodable: Encodable, token: String) async -> Bool {
        do {
            _ = try await IntegrationHTTP.post(
                "https://api.mdblist.com" + path,
                headers: ["Accept": "application/json", "Authorization": "Bearer \(token)"],
                json: encodable,
                as: EmptyResponse.self
            )
            return true
        } catch {
            log.error("MDBList write to \(path, privacy: .public) failed: \(error, privacy: .public)")
            return false
        }
    }
}

extension MDBListClient {
    /// The ratings for one title with the viewer's own credential: a pasted key, else a
    /// connected account. Shared by the detail page and the Home hero, as upstream's
    /// `getRatingsForMeta` serves both; `nil` without a credential or an IMDb id.
    @MainActor
    static func ratingsForViewer(
        imdbId: String?, id: String, type: ContentType, settings: AppSettings
    ) async -> MDBListRatings? {
        guard settings.mdblist.enabled,
              let imdbId = imdbId?.nilIfBlank ?? imdbIdIfCinemeta(id) else { return nil }
        let apiKey = settings.mdblist.apiKey.trimmingCharacters(in: .whitespaces)
        let token = apiKey.isEmpty ? (await MDBListSession.token(settings.tracking) ?? "") : ""
        guard !apiKey.isEmpty || !token.isEmpty else { return nil }
        return await shared.ratings(imdbId: imdbId, contentType: type, apiKey: apiKey, token: token)
    }

    /// Cinemeta ids are IMDb ids; other addons prefix their own namespace.
    static func imdbIdIfCinemeta(_ id: String) -> String? {
        id.hasPrefix("tt") ? id.split(separator: ":").first.map(String.init) : nil
    }
}
