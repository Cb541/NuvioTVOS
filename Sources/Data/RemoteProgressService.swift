import Foundation
import Observation

/// Fills Continue Watching from a tracking account rather than from this device.
///
/// `watch_progress_source` had been stored, synced and shown in Settings since the port began,
/// and read by nothing: choosing Trakt changed no pixel. This is the reader.
///
/// Two things make it more than a fetch. Trakt reports progress as a **percentage**, with no
/// duration, so the entries it produces carry a synthetic 100-second duration — `fraction` is
/// what every caller actually reads, and it comes out right. And Trakt knows only IMDb ids, so a
/// title watched on the phone and never on this Apple TV has no artwork here; the missing
/// previews are resolved through the installed metadata addons before the rail is built,
/// otherwise those rows would be silently dropped for want of a poster.
@Observable
@MainActor
final class RemoteProgressService {
    private(set) var isRefreshing = false
    private(set) var lastRefresh: Date?
    private(set) var mdbListSyncStatus: String?
    /// Rows adopted from the account on the last pass, so a source change can retract them.
    private(set) var adoptedVideoIds: Set<String> = []
    /// Rows already looked up on TMDB, successfully or not. A title with genuinely no still on
    /// TMDB must not be retried on every appearance of Home.
    private var enrichedVideoIds: Set<String> = []
    private var lastSource: WatchProgressSource?

    private let client: StremioClient

    init(client: StremioClient = .shared) {
        self.client = client
    }

    /// Trakt's own resume points expire on their side; refreshing more often than this mostly
    /// spends the account's rate limit.
    private static let minimumInterval: TimeInterval = 120

    func refreshIfNeeded(
        settings: AppSettings,
        library: LibraryStore,
        addons: AddonStore,
        force: Bool = false
    ) async {
        let source = settings.effectiveWatchProgressSource
        guard source != .local else { return }
        if !force, lastSource == source, let last = lastRefresh, Date().timeIntervalSince(last) < Self.minimumInterval {
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        var adopted: Set<String> = []
        if source == .trakt {
            let clientId = settings.tracking.traktClientId
            let token = settings.tracking.traktAccessToken
            guard !clientId.isEmpty, !token.isEmpty else { return }
            let items = await TraktClient.shared.playbackProgress(clientId: clientId, token: token)
            for item in items {
                guard let entry = Self.progress(from: item) else { continue }
                if adopt(entry, into: library) { adopted.insert(entry.videoId) }
                if library.cachedPreview(contentType: entry.contentType, contentId: entry.contentId) == nil,
                   let preview = await preview(for: item, addons: addons) {
                    library.cache(preview)
                }
            }
        } else if source == .mdblist {
            guard var token = await MDBListSession.token(settings.tracking) else {
                mdbListSyncStatus = "MDBList sign-in needs to be refreshed."
                return
            }
            mdbListSyncStatus = "Syncing watched history and progress…"
            var snapshot = await MDBListClient.shared.syncSnapshot(token: token)
            guard !Task.isCancelled, settings.effectiveWatchProgressSource == .mdblist,
                  settings.tracking.mdbListAccessToken == token else { return }

            // Invalid or rotated bearer tokens can affect both reads. Try the refresh grant
            // once, but do not clear a working session just because one sync endpoint failed.
            if snapshot.bothUnauthorized, !settings.tracking.mdbListRefreshToken.isEmpty,
               let renewed = await MDBListSession.renew(settings.tracking) {
                token = renewed
                snapshot = await MDBListClient.shared.syncSnapshot(token: token)
            }
            guard !Task.isCancelled, settings.effectiveWatchProgressSource == .mdblist else { return }
            guard settings.tracking.mdbListAccessToken == token else {
                mdbListSyncStatus = "MDBList account authorization changed. Reconnect and retry synchronization."
                return
            }

            var failures: [String] = []
            let playback: [MDBListClient.PlaybackEntry]
            let history: [MDBListClient.WatchedEntry]
            switch snapshot.playback {
            case .success(let items): playback = items
            case .failure(let failure):
                playback = []
                failures.append(failure.localizedDescription)
            }
            switch snapshot.history {
            case .success(let items): history = items
            case .failure(let failure):
                history = []
                failures.append(failure.localizedDescription)
            }
            // A failed half should not block importing the other half. Keep local history and
            // previous progress intact; only adopt entries actually returned by the service.
            if failures.count == 2 {
                mdbListSyncStatus = "MDBList sync failed: \(failures.joined(separator: "; "))."
                lastRefresh = Date()
                lastSource = source
                return
            }
            var entries = playback.compactMap { Self.progress(from: $0) }
            for item in history {
                guard let updatedAt = item.watchedAt else { continue }
                let videoId: String
                if item.contentType == .series {
                    guard let season = item.season, let episode = item.episode else { continue }
                    videoId = "\(item.contentId):\(season):\(episode)"
                } else {
                    videoId = item.contentId
                }
                entries.append(WatchProgress(contentId: item.contentId, contentType: item.contentType.rawValue,
                    videoId: videoId, season: item.season, episode: item.episode,
                    positionSeconds: 100, durationSeconds: 100, updatedAt: updatedAt, percentageOnly: true))
            }
            // A progress record without metadata cannot appear in Continue Watching.
            // Prioritize unfinished titles and finished series (Next Up), not the most
            // recently completed films. Resolve aliases before applying episode history.
            var titles: [String: String] = [:]
            for item in history {
                if let title = item.title?.nilIfBlank {
                    titles["\(item.contentType.rawValue)|\(item.contentId)"] = title
                }
            }
            for item in playback {
                if let title = item.title?.nilIfBlank {
                    titles["\(item.contentType.rawValue)|\(item.contentId)"] = title
                }
            }
            var previews = library.mdbListPreviewIndex()
            var previewBudget = 24
            var fallbackBudget = 64
            let threshold = settings.watchedThreshold
            let cutoff = LibraryStore.cutoffDate(withinDays: settings.tracking.continueWatchingDaysCap)
            let recent = entries.filter { entry in
                (entry.contentType == "series" || entry.isInProgress(threshold: threshold))
                    && (entry.updatedAt == .distantPast || (cutoff.map { entry.updatedAt >= $0 } ?? true))
            }.sorted {
                if $0.isInProgress(threshold: threshold) != $1.isInProgress(threshold: threshold) {
                    return $0.isInProgress(threshold: threshold)
                }
                return $0.updatedAt > $1.updatedAt
            }
            var hydrated = Set<String>()
            for entry in recent {
                guard !Task.isCancelled, settings.effectiveWatchProgressSource == .mdblist,
                      settings.tracking.mdbListAccessToken == token else { return }
                let key = "\(entry.contentType)|\(entry.contentId)"
                guard hydrated.insert(key).inserted else { continue }
                let existing = previews[key]
                let localID = existing?.id ?? entry.contentId
                // A previously cached poster does not imply the season/episode list exists.
                let needsEpisodes = entry.contentType == "series" && library.seriesEpisodes[localID]?.isEmpty != false
                let needsArtwork = existing?.sourceAddonBaseUrl == nil && existing?.poster == nil
                if previewBudget > 0, existing == nil || needsEpisodes || needsArtwork {
                    previewBudget -= 1
                    let ids = localID == entry.contentId ? [localID] : [localID, entry.contentId]
                    search: for id in ids {
                        for addon in addons.addonsProviding(resource: "meta", type: entry.contentType, id: id) {
                            if let meta = try? await client.fetchMeta(addon: addon, type: entry.contentType, id: id) {
                                guard !Task.isCancelled, settings.effectiveWatchProgressSource == .mdblist,
                                      settings.tracking.mdbListAccessToken == token else { return }
                                let fetched = meta.preview()
                                // Keep the locally used identity when metadata is available
                                // under an alternate ID, so existing resume points still match.
                                var preview = fetched
                                preview.id = existing?.id ?? fetched.id
                                library.cache(preview)
                                previews[key] = preview
                                if entry.contentType == "series" {
                                    library.cacheEpisodes(meta.episodeRefs, forContentId: preview.id)
                                }
                                break search
                            }
                        }
                    }
                }
                // A real title from the account can still make the resume row usable
                // without poster art, even if the metadata addon is temporarily down.
                if previews[key] == nil, fallbackBudget > 0, let title = titles[key] {
                    fallbackBudget -= 1
                    let preview = MetaPreview(id: entry.contentId, type: ContentType.from(entry.contentType),
                                              rawType: entry.contentType, name: title,
                                              imdbId: Self.imdbId(fromContentId: entry.contentId))
                    library.cache(preview)
                    previews[key] = preview
                }
            }
            guard !Task.isCancelled, settings.effectiveWatchProgressSource == .mdblist,
                  settings.tracking.mdbListAccessToken == token else { return }
            // Index existing progress once. Mapping aliases fixes Next Up and resume
            // when the catalog uses a custom episode ID rather than IMDb:S:E.
            let videos = library.mdbListEpisodeVideoIndex()
            entries = entries.map { entry in
                let localID = previews["\(entry.contentType)|\(entry.contentId)"]?.id ?? entry.contentId
                let videoId: String?
                if let season = entry.season, let episode = entry.episode {
                    videoId = videos[LibraryStore.mdbListEpisodeKey(localID, season, episode)]
                } else {
                    videoId = nil
                }
                return LibraryStore.mappedMDBListProgress(entry, contentId: localID, episodeVideoId: videoId)
            }
            let count = library.adoptProgressBatch(entries)
            adopted.formUnion(entries.map(\.videoId))
            let missing = entries.filter {
                $0.isInProgress(threshold: threshold)
                    && library.cachedPreview(contentType: $0.contentType, contentId: $0.contentId) == nil
            }.count
            let summary = "Synced \(history.count) watched titles/episodes and \(playback.count) resume points (\(count) updated)."
                + (missing == 0 ? "" : " \(missing) resume points are waiting for title metadata.")
            mdbListSyncStatus = failures.isEmpty ? summary : "\(summary) Partial sync: \(failures.joined(separator: "; "))."
        } else {
            let clientId = settings.tracking.simklClientId
            let token = settings.tracking.simklAccessToken
            guard !clientId.isEmpty, !token.isEmpty else { return }
            let items = (try? await SimklClient.shared.playbackProgress(
                clientId: clientId, token: token
            )) ?? []
            for item in items {
                guard let entry = Self.progress(from: item) else { continue }
                if adopt(entry, into: library) { adopted.insert(entry.videoId) }
                if library.cachedPreview(contentType: entry.contentType, contentId: entry.contentId) == nil {
                    library.cache(MetaPreview(
                        id: item.contentId,
                        type: item.type,
                        rawType: item.type.apiString(),
                        name: item.title,
                        poster: item.poster,
                        imdbId: Self.imdbId(fromContentId: item.contentId)
                    ))
                }
            }
        }
        lastRefresh = Date()
        lastSource = source
        adoptedVideoIds = adopted
    }

    /// A companion callback has a measured position and duration, unlike an account
    /// estimate. Save locally in LibraryStore first, then send to the selected account.
    func reportExternalPlayback(
        _ session: ExternalPlaybackSession, receipt: ExternalPlaybackReceipt, settings: AppSettings
    ) async {
        guard settings.effectiveWatchProgressSource == .mdblist else { return }
        guard let token = await MDBListSession.token(settings.tracking) else {
            mdbListSyncStatus = "External playback saved locally. Reconnect MDBList to send progress."
            return
        }
        let type = ContentType.from(session.contentType)
        guard type == .movie || (type == .series && session.season != nil && session.episode != nil) else { return }
        let percentage = receipt.position / receipt.duration * 100
        let action: MDBListClient.ScrobbleAction = percentage >= settings.watchedThreshold * 100 ? .stop : .pause
        let success = await MDBListClient.shared.scrobble(
            action, contentId: session.contentId, contentType: type, imdbId: session.imdbId,
            season: session.season, episode: session.episode, progressPercent: percentage,
            minProgress: Int((settings.watchedThreshold * 100).rounded()), token: token
        )
        guard settings.effectiveWatchProgressSource == .mdblist,
              settings.tracking.mdbListAccessToken == token else { return }
        lastRefresh = nil
        mdbListSyncStatus = success ? "External player progress synced to MDBList."
            : "External playback saved locally, but MDBList did not accept the update."
    }

    /// Removes a title's resume points from whichever service is supplying them.
    ///
    /// A no-op on the local setting, which is the default — there is nothing remote to remove and
    /// nothing that would bring the row back.
    ///
    /// Failures are swallowed on purpose. The local removal has already happened and is what the
    /// viewer asked for; an error here means the row may return on a later sync, which is worse
    /// than silence but much better than an alert about a tracking account over a gesture that
    /// was about tidying up a rail.
    func removeRemoteProgress(
        contentId: String,
        season: Int? = nil,
        episode: Int? = nil,
        settings: AppSettings
    ) async {
        switch settings.effectiveWatchProgressSource {
        case .trakt:
            let clientId = settings.tracking.traktClientId
            let token = settings.tracking.traktAccessToken
            guard !clientId.isEmpty, !token.isEmpty else { return }
            let items = await TraktClient.shared.playbackProgress(clientId: clientId, token: token)
            let sessions = items.compactMap { item -> RemoteResumePointRemoval.Session? in
                guard let sessionId = item.sessionId else { return nil }
                return .init(
                    sessionId: sessionId, contentId: item.imdbId,
                    season: item.season, episode: item.episode
                )
            }
            for id in RemoteResumePointRemoval.sessions(
                in: sessions, contentId: contentId, season: season, episode: episode
            ) {
                try? await TraktClient.shared.deletePlayback(
                    sessionId: id, clientId: clientId, token: token
                )
            }
        case .simkl:
            let clientId = settings.tracking.simklClientId
            let token = settings.tracking.simklAccessToken
            guard !clientId.isEmpty, !token.isEmpty else { return }
            let items = (try? await SimklClient.shared.playbackProgress(
                clientId: clientId, token: token
            )) ?? []
            let sessions = items.compactMap { item -> RemoteResumePointRemoval.Session? in
                guard let sessionId = item.sessionId else { return nil }
                return .init(
                    sessionId: sessionId, contentId: item.contentId,
                    season: item.season, episode: item.episode
                )
            }
            for id in RemoteResumePointRemoval.sessions(
                in: sessions, contentId: contentId, season: season, episode: episode
            ) {
                try? await SimklClient.shared.deletePlayback(
                    sessionId: id, clientId: clientId, token: token
                )
            }
        case .mdblist:
            guard let token = await MDBListSession.token(settings.tracking) else { return }
            let sessions = await MDBListClient.shared.playback(token: token)
                .compactMap { item -> RemoteResumePointRemoval.Session? in
                    guard let playbackId = item.playbackId else { return nil }
                    return .init(
                        sessionId: playbackId, contentId: item.contentId,
                        season: item.season, episode: item.episode
                    )
                }
            for id in RemoteResumePointRemoval.sessions(
                in: sessions, contentId: contentId, season: season, episode: episode
            ) {
                _ = await MDBListClient.shared.deletePlayback(id: id, token: token)
            }
            // The resume point and the scrobble session are separate records: deleting one and
            // leaving the other means the next sync writes the row back. Same defect Simkl's
            // `delete-playback` fixed in 1.0.26.
            await MDBListClient.shared.clearScrobble(
                contentId: contentId,
                contentType: ContentType.from(
                    season != nil ? ContentType.series.apiString() : ContentType.movie.apiString()
                ),
                imdbId: contentId.hasPrefix("tt") ? contentId : nil,
                season: season,
                episode: episode,
                token: token
            )
        default:
            return
        }
        // The cached refresh timestamp would otherwise hold the removal invisible until the
        // minimum interval elapsed.
        lastRefresh = nil
    }

    private func adopt(_ entry: WatchProgress, into library: LibraryStore) -> Bool {
        // A position recorded on this device is the better one: it has a real duration and is
        // the exact point the engine can seek to. Remote percentages only fill gaps/newer rows.
        if let local = library.progress(forVideoId: entry.videoId), local.updatedAt >= entry.updatedAt {
            return false
        }
        library.adoptProgress(entry)
        return true
    }

    /// Maps one Trakt resume point onto our record.
    ///
    /// Split out and `nonisolated` so the percentage arithmetic and the episode id format can be
    /// tested without a network or a store.
    nonisolated static func progress(from item: TraktClient.PlaybackItem) -> WatchProgress? {
        guard item.progress > 0 else { return nil }
        let videoId: String
        if item.type == .series, let season = item.season, let episode = item.episode {
            videoId = "\(item.imdbId):\(season):\(episode)"
        } else {
            videoId = item.imdbId
        }
        return WatchProgress(
            contentId: item.imdbId,
            contentType: item.type.rawValue,
            videoId: videoId,
            season: item.season,
            episode: item.episode,
            // Trakt gives a percentage and no duration. A nominal 100-second duration makes
            // `fraction` exact, which is the only thing the rail reads; the player still resumes
            // from whatever this device recorded, never from here.
            positionSeconds: min(100, max(0, item.progress)),
            durationSeconds: 100,
            updatedAt: item.pausedAt ?? Date(), percentageOnly: true
        )
    }

    /// Use actual runtime when MDBList includes it; otherwise use the nominal duration for
    /// the progress fraction. A nominal duration is not an exact playback resume position.
    nonisolated static func progress(from item: MDBListClient.PlaybackEntry) -> WatchProgress? {
        guard item.progressPercent.isFinite, item.progressPercent > 0 else { return nil }
        let videoId: String
        if item.contentType == .series, let episode = item.episode {
            videoId = "\(item.contentId):\(item.season ?? 0):\(episode)"
        } else {
            videoId = item.contentId
        }
        return WatchProgress(
            contentId: item.contentId,
            contentType: item.contentType.rawValue,
            videoId: videoId,
            season: item.season,
            episode: item.episode,
            positionSeconds: (item.runtimeMinutes.flatMap { $0 > 0 ? Double($0) * 60 : nil } ?? 100) * min(100, max(0, item.progressPercent)) / 100,
            durationSeconds: (item.runtimeMinutes.flatMap { $0 > 0 ? Double($0) * 60 : nil } ?? 100),
            updatedAt: item.updatedAt ?? .distantPast, percentageOnly: (item.runtimeMinutes ?? 0) <= 0
        )
    }

    nonisolated static func progress(from item: SimklClient.PlaybackItem) -> WatchProgress? {
        guard item.progress > 0 else { return nil }
        let videoId: String
        if item.type == .series, let episode = item.episode {
            videoId = "\(item.contentId):\(item.season ?? 0):\(episode)"
        } else {
            videoId = item.contentId
        }
        let duration = item.durationSeconds > 0 ? item.durationSeconds : 100
        return WatchProgress(
            contentId: item.contentId,
            contentType: item.type.rawValue,
            videoId: videoId,
            season: item.season,
            episode: item.episode,
            positionSeconds: duration * item.progress / 100,
            durationSeconds: duration,
            updatedAt: item.pausedAt ?? Date()
        )
    }

    // MARK: TMDB enrichment

    /// Episode stills for Continue Watching rows that have none — the reader for
    /// `tmdb_enrich_continue_watching`.
    ///
    /// The rail falls back to the series backdrop when an episode has no still, so every row of a
    /// show looks identical and you cannot tell at a glance which episode you stopped on. That is
    /// what this fixes, and it is why it only ever fills blanks.
    func enrichContinueWatching(
        _ entries: [ContinueWatchingEntry],
        settings: AppSettings,
        library: LibraryStore
    ) async {
        guard settings.tmdb.enrichContinueWatching, settings.tmdb.isUsable else { return }
        let missing = entries.filter {
            $0.episodeThumbnail?.nilIfBlank == nil && $0.progress.season != nil && $0.progress.episode != nil
        }
        guard !missing.isEmpty else { return }

        for entry in missing.prefix(Self.enrichmentBudget) {
            let key = entry.progress.videoId
            guard !enrichedVideoIds.contains(key) else { continue }
            enrichedVideoIds.insert(key)

            guard let imdbId = entry.preview.imdbId ?? Self.imdbId(fromContentId: entry.progress.contentId),
                  let season = entry.progress.season,
                  let episode = entry.progress.episode
            else { continue }

            let tmdbId = await TMDBClient.shared.tmdbId(
                imdbId: imdbId, type: .series, apiKey: settings.tmdb.apiKey
            )
            guard let tmdbId else { continue }
            let details = await TMDBClient.shared.seasonEpisodes(
                tmdbId: tmdbId,
                season: season,
                apiKey: settings.tmdb.apiKey,
                language: settings.tmdb.language
            )
            guard let still = details.first(where: { $0.episode == episode })?.still else { continue }
            library.cacheEpisodeThumbnail(still, forVideoId: key)
        }
    }

    /// A rail is a handful of rows; without a cap a viewer with a long history would fire off one
    /// TMDB round trip per row on every appearance of Home.
    private static let enrichmentBudget = 12

    nonisolated static func imdbId(fromContentId contentId: String) -> String? {
        contentId.hasPrefix("tt") ? String(contentId.split(separator: ":")[0]) : nil
    }

    private func preview(for item: TraktClient.PlaybackItem, addons: AddonStore) async -> MetaPreview? {
        let candidates = addons.addonsProviding(
            resource: "meta", type: item.type.rawValue, id: item.imdbId
        )
        for addon in candidates {
            if let meta = try? await client.fetchMeta(
                addon: addon, type: item.type.rawValue, id: item.imdbId
            ) {
                return meta.preview()
            }
        }
        return nil
    }
}
