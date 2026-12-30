import Foundation
import Observation

// MARK: - Records

/// Playback position for one video (a movie, or one episode of a series).
struct WatchProgress: Codable, Hashable, Identifiable {
    var contentId: String
    var contentType: String
    var videoId: String
    var season: Int?
    var episode: Int?
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date
    var percentageOnly: Bool? = nil

    var id: String { videoId }

    var fraction: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1, max(0, positionSeconds / durationSeconds))
    }

    func isFinished(threshold: Double) -> Bool { fraction >= threshold }

    func isInProgress(threshold: Double) -> Bool {
        positionSeconds > 0 && !isFinished(threshold: threshold)
    }

    var remainingSeconds: Double { max(0, durationSeconds - positionSeconds) }

    /// Shared translated label for the source picker and Continue Watching cards.
    var remainingLabel: String {
        if percentageOnly == true {
            return "\(Int((fraction * 100).rounded()))% watched"
        }
        let minutes = Int(remainingSeconds / 60)
        guard minutes > 0 else {
            return L10n.text("card.almost_done", fallback: "Almost done")
        }
        return L10n.format("card.remaining_minutes",
                           fallback: "%@ min left", "\(minutes)")
    }
}

/// An entry the user explicitly saved to their library.
struct SavedLibraryItem: Codable, Hashable, Identifiable {
    var preview: MetaPreview
    var addedAt: Date
    var id: String { preview.rowKey }
}

/// A resolved Continue Watching row entry — a saved position plus the artwork to draw it.
struct ContinueWatchingEntry: Identifiable, Hashable {
    var progress: WatchProgress
    var preview: MetaPreview
    var episodeTitle: String?
    /// Episode still, when one was cached and the viewer wants thumbnails in the rail.
    var episodeThumbnail: String?
    /// True when the row points at an episode the viewer has not started — the case the
    /// "blur next up" preference is about.
    var isNextUp: Bool = false
    var id: String { progress.videoId }
}

// MARK: - Store

/// The last season actually opened for playback, including handoffs to
/// players that cannot report their playback position back to Nuvio.
private struct RecentPlayedSeason: Codable {
    var season: Int
    var updatedAt: Date
}

@Observable
@MainActor
final class LibraryStore {
    private(set) var progress: [String: WatchProgress] = [:]
    private var playedSeasons: [String: RecentPlayedSeason] = [:]
    private(set) var library: [SavedLibraryItem] = []
    /// Artwork cache so Continue Watching can render without refetching every meta.
    private(set) var previewCache: [String: MetaPreview] = [:]
    private(set) var episodeThumbnails: [String: String] = [:]
    /// Library rows removed on this device but not yet deleted on the account. Without these a
    /// removal would simply be re-adopted from the remote snapshot on the next sync.
    private(set) var pendingLibraryDeletions: [String] = []
    /// The same, for watch progress, keyed by video id — which is what the account's delete RPC
    /// takes. Progress rows are removed by two viewer actions, not one: taking a title out of
    /// Continue Watching, and marking something unwatched. Both wrote only locally, so the next
    /// sync pulled the row back and silently undid them.
    private(set) var pendingProgressDeletions: [String] = []

    private let progressFile = JSONFileStore<[String: WatchProgress]>(filename: "watch-progress.json")
    // Profile-scoped, durable and bounded to the one current companion-player launch.
    private let externalPlaybackFile = JSONFileStore<[ExternalPlaybackSession]>(
        filename: "external-playback-session.json", durability: .critical
    )
    // This must not be purged with playback cache: it also tracks external
    // player launches, where Nuvio receives no subsequent WatchProgress.
    private let playedSeasonsFile = JSONFileStore<[String: RecentPlayedSeason]>(
        filename: "recent-played-seasons.json", durability: .critical
    )
    private let libraryFile = JSONFileStore<[SavedLibraryItem]>(filename: "library.json")
    private let previewFile = JSONFileStore<[String: MetaPreview]>(filename: "preview-cache.json")
    private let thumbnailFile = JSONFileStore<[String: String]>(filename: "episode-thumbnails.json")
    private let deletionFile = JSONFileStore<[String]>(filename: "library-deletions.json")
    /// Durable, unlike its sibling above: a purged deletion queue silently resurrects the rows
    /// it was holding, which is the bug this queue exists to prevent. `library-deletions.json`
    /// has the same weakness, but flipping it now would strand any queue already written to the
    /// purgeable location — the legacy migration only reads the pre-split path — so that one
    /// wants its own change with a migration read, not a drive-by here.
    private let progressDeletionFile = JSONFileStore<[String]>(
        filename: "progress-deletions.json", durability: .critical
    )
    private let episodeFile = JSONFileStore<[String: [SeriesEpisodeRef]]>(filename: "series-episodes.json")

    /// Episode lists per series, so Next Up can name the episode that follows one just
    /// finished without an addon round trip on the first frame of Home.
    private(set) var seriesEpisodes: [String: [SeriesEpisodeRef]] = [:]

    init() {
        progress = progressFile.load() ?? [:]
        playedSeasons = playedSeasonsFile.load() ?? [:]
        library = libraryFile.load() ?? []
        previewCache = previewFile.load() ?? [:]
        episodeThumbnails = thumbnailFile.load() ?? [:]
        seriesEpisodes = episodeFile.load() ?? [:]
        pendingLibraryDeletions = deletionFile.load() ?? []
        pendingProgressDeletions = progressDeletionFile.load() ?? []
        refreshTopShelf()
    }

    // MARK: Progress

    func progress(forVideoId videoId: String) -> WatchProgress? { progress[videoId] }

    /// Called when a resolved episode stream is opened, including external
    /// player handoffs. Unlike WatchProgress, no duration or native player
    /// callback is needed to retain the most recently played season.
    func rememberPlayedSeason(contentId: String, contentType: String, season: Int?) {
        guard let season, season >= 0, !contentId.isEmpty,
              contentType == "series" else { return }
        let key = "\(contentType)|\(contentId)"
        playedSeasons[key] = RecentPlayedSeason(season: season, updatedAt: Date())
        playedSeasonsFile.save(playedSeasons)
    }

    /// Actual watch-progress timestamps and external-player launch timestamps
    /// are comparable. The most recent wins. Existing users' watch histories
    /// therefore work immediately without any migration.
    func lastPlayedSeason(contentId: String, contentType: String) -> Int? {
        guard !contentId.isEmpty, contentType == "series" else { return nil }
        let saved = playedSeasons["\(contentType)|\(contentId)"]
        let latestProgress = progress.values
            .filter { $0.contentId == contentId &&
                      $0.contentType == contentType && $0.season != nil }
            .max { $0.updatedAt < $1.updatedAt }
        if let latestProgress,
           saved == nil || latestProgress.updatedAt > saved!.updatedAt {
            return latestProgress.season
        }
        return saved?.season ?? latestProgress?.season
    }

    func record(
        contentId: String,
        contentType: String,
        videoId: String,
        season: Int?,
        episode: Int?,
        position: Double,
        duration: Double,
        preview: MetaPreview?
    ) {
        guard duration > 0 else { return }
        progress[videoId] = WatchProgress(
            contentId: contentId,
            contentType: contentType,
            videoId: videoId,
            season: season,
            episode: episode,
            positionSeconds: position,
            durationSeconds: duration,
            updatedAt: Date()
        )
        if let preview { previewCache["\(contentType)|\(contentId)"] = preview }
        cancelProgressDeletion(videoId)
        persistProgress()
    }

    func beginExternalPlayback(_ request: PlaybackRequest) -> ExternalPlaybackSession {
        let session = ExternalPlaybackSession(
            id: UUID(), createdAt: Date(), contentId: request.contentId,
            contentType: request.contentType, videoId: request.videoId,
            season: request.season, episode: request.episode, imdbId: request.imdbId
        )
        if cachedPreview(contentType: request.contentType, contentId: request.contentId) == nil {
            let preview = request.preview ?? MetaPreview(
                id: request.contentId, type: ContentType.from(request.contentType),
                rawType: request.contentType,
                name: request.sourceRequest?.contentName ?? request.title,
                poster: request.poster, background: request.backdrop, logo: request.logo,
                imdbId: request.imdbId
            )
            cache(preview)
        }
        externalPlaybackFile.save([session])
        return session
    }

    func cancelExternalPlayback(_ id: UUID) {
        guard externalPlaybackFile.load()?.first?.id == id else { return }
        externalPlaybackFile.save([])
    }

    func acceptExternalPlayback(_ receipt: ExternalPlaybackReceipt) -> ExternalPlaybackSession? {
        guard let session = externalPlaybackFile.load()?.first,
              session.id == receipt.sessionId,
              Date().timeIntervalSince(session.createdAt) >= 0,
              Date().timeIntervalSince(session.createdAt) <= 7 * 24 * 60 * 60
        else { return nil }
        // Consume before recording, so a repeated delivery cannot create another watch.
        // A foreground account refresh may already have supplied a remote row; the actual
        // position just reported by the companion is the newer local playback event.
        externalPlaybackFile.save([])
        guard receipt.position > 0 else { return nil }
        record(contentId: session.contentId, contentType: session.contentType,
               videoId: session.videoId, season: session.season, episode: session.episode,
               position: receipt.position, duration: receipt.duration,
               preview: cachedPreview(contentType: session.contentType, contentId: session.contentId))
        return session
    }

    func clearProgress(videoId: String) {
        guard progress.removeValue(forKey: videoId) != nil else { return }
        recordProgressDeletion([videoId])
        persistProgress()
    }

    func clearProgress(contentId: String) {
        let removed = progress.values.filter { $0.contentId == contentId }.map(\.videoId)
        guard !removed.isEmpty else { return }
        progress = progress.filter { $0.value.contentId != contentId }
        recordProgressDeletion(removed)
        persistProgress()
    }

    func markWatched(contentId: String, contentType: String, videoId: String, season: Int?, episode: Int?, duration: Double) {
        progress[videoId] = WatchProgress(
            contentId: contentId, contentType: contentType, videoId: videoId,
            season: season, episode: episode,
            positionSeconds: max(duration, 1), durationSeconds: max(duration, 1),
            updatedAt: Date()
        )
        cancelProgressDeletion(videoId)
        persistProgress()
    }

    func isWatched(videoId: String, threshold: Double) -> Bool {
        progress[videoId]?.isFinished(threshold: threshold) ?? false
    }

    /// Continue Watching rail contents: in-flight items, finished ones dropped, ordered by the
    /// viewer's `continue_watching_sort_mode`.
    ///
    /// `withinDays` is the viewer's cap from Tracking settings. A row you abandoned eight months
    /// ago is not something you are in the middle of, and leaving it there pushes what you *are*
    /// watching off the end of the rail. Zero or less means no cap.
    func continueWatching(
        threshold: Double,
        sort: ContinueWatchingSortMode = .recentlyWatched,
        withinDays: Int = 0,
        nextUp: NextUpOptions = NextUpOptions()
    ) -> [ContinueWatchingEntry] {
        let cutoff = Self.cutoffDate(withinDays: withinDays)
        let unfinished = progress.values
            .filter { $0.isInProgress(threshold: threshold) }
            .filter { item in cutoff.map { item.updatedAt >= $0 } ?? true }
            .sorted { $0.updatedAt > $1.updatedAt }

        // Overtaken partial episodes should no longer hide the next unwatched episode.
        var completions: [String: [StaleResume.Completion]] = [:]
        for item in progress.values where item.isFinished(threshold: threshold) {
            guard let season = item.season, let episode = item.episode else { continue }
            completions[item.contentId, default: []].append(
                .init(season: season, episode: episode, completedAt: item.updatedAt)
            )
        }

        // One row per title — the most recent episode represents the whole series.
        var seenContent = Set<String>()
        var entries: [ContinueWatchingEntry] = []
        for item in unfinished {
            if item.season != nil, !StaleResume.isActive(item, completions: completions[item.contentId] ?? [], fromFurthest: nextUp.fromFurthestEpisode) { continue }
            let contentKey = "\(item.contentType)|\(item.contentId)"
            guard !seenContent.contains(contentKey) else { continue }
            seenContent.insert(contentKey)
            guard let preview = previewCache[contentKey] else { continue }
            let episodeTitle: String? = {
                guard let season = item.season, let episode = item.episode else { return nil }
                return String(format: "S%02dE%02d", season, episode)
            }()
            entries.append(ContinueWatchingEntry(
                progress: item,
                preview: preview,
                episodeTitle: episodeTitle,
                episodeThumbnail: episodeThumbnails[item.videoId],
                // Below 2% the viewer effectively never saw the episode, so the still is a
                // spoiler for what the blur preference calls "next up".
                isNextUp: item.fraction < 0.02
            ))
        }
        entries += projectedNextUp(
            threshold: threshold, cutoff: cutoff, excluding: seenContent, options: nextUp
        )
        // `seenContent` only dedupes ids that are literally equal. Two addons keying the same
        // show differently get past it, and the rail shows one series twice, each row offering a
        // different next episode. See `SeriesIdentity`.
        entries = SeriesIdentity.deduplicated(
            entries,
            contentId: { $0.progress.contentId },
            imdbId: { $0.preview.imdbId },
            activity: { $0.progress.updatedAt }
        )
        return sorted(entries, by: sort)
    }

    /// Series whose latest episode is finished, offered their next one.
    ///
    /// Without this the rail only ever holds half-watched episodes, so finishing one removes
    /// the series from Home entirely and the viewer has to go and find the next episode
    /// themselves. See `NextUpProjection`.
    private func projectedNextUp(
        threshold: Double,
        cutoff: Date?,
        excluding represented: Set<String>,
        options: NextUpOptions
    ) -> [ContinueWatchingEntry] {
        guard options.isEnabled else { return [] }

        // Every finished episode, by series, newest activity first.
        var watchedBySeries: [String: [(progress: WatchProgress, episode: SeriesEpisodeRef)]] = [:]
        for item in progress.values where item.isFinished(threshold: threshold) {
            guard item.season != nil, item.episode != nil else { continue }
            guard let episodes = seriesEpisodes[item.contentId] else { continue }
            guard let episode = episodes.first(where: { $0.videoId == item.videoId }) else { continue }
            watchedBySeries[item.contentId, default: []].append((item, episode))
        }

        var entries: [ContinueWatchingEntry] = []
        for (contentId, watched) in watchedBySeries {
            let key = "series|\(contentId)"
            guard !represented.contains(key), let preview = previewCache[key] else { continue }
            guard !NextUpDismissal.isDismissed(contentId: contentId, keys: options.dismissedKeys)
            else { continue }

            // The rail's own cap applies to the activity that seeded the row, not to the
            // episode being offered — which has no timestamp of its own.
            let lastWatched = watched.map(\.progress.updatedAt).max() ?? .distantPast
            if let cutoff, lastWatched < cutoff { continue }

            let anchor = NextUpProjection.anchor(
                watched: watched.map { ($0.episode, $0.progress.updatedAt) },
                fromFurthest: options.fromFurthestEpisode
            )
            guard let next = NextUpProjection.next(
                in: seriesEpisodes[contentId] ?? [],
                isWatched: { [weak self] videoId in
                    self?.progress[videoId]?.isFinished(threshold: threshold) ?? false
                },
                after: anchor,
                allowsUnaired: options.allowsUnaired
            ) else { continue }

            let seed = watched.first?.progress
            entries.append(ContinueWatchingEntry(
                progress: WatchProgress(
                    contentId: contentId,
                    contentType: seed?.contentType ?? "series",
                    videoId: next.videoId,
                    season: next.season,
                    episode: next.episode,
                    // Nothing watched of it yet, which is exactly what the card should draw.
                    positionSeconds: 0,
                    durationSeconds: 0,
                    // The series sorts by when it was last watched, not by an episode that has
                    // never been opened.
                    updatedAt: lastWatched
                ),
                preview: preview,
                episodeTitle: String(format: "S%02dE%02d", next.season, next.episode),
                episodeThumbnail: next.thumbnail ?? episodeThumbnails[next.videoId],
                isNextUp: true
            ))
        }
        return entries
    }

    /// Split out so the cap can be tested without building a store, and so "no cap" has exactly
    /// one definition rather than one per caller.
    nonisolated static func cutoffDate(withinDays days: Int, now: Date = Date()) -> Date? {
        guard days > 0 else { return nil }
        return now.addingTimeInterval(-Double(days) * 86_400)
    }

    private func sorted(
        _ entries: [ContinueWatchingEntry],
        by mode: ContinueWatchingSortMode
    ) -> [ContinueWatchingEntry] {
        switch mode {
        case .recentlyWatched:
            return entries  // already newest-first
        case .recentlyAdded:
            let addedAt = Dictionary(
                library.map { ($0.id, $0.addedAt) },
                uniquingKeysWith: { first, _ in first }
            )
            return entries.sorted {
                (addedAt[$0.preview.rowKey] ?? .distantPast)
                    > (addedAt[$1.preview.rowKey] ?? .distantPast)
            }
        case .alphabetical:
            return entries.sorted {
                $0.preview.name.localizedCaseInsensitiveCompare($1.preview.name) == .orderedAscending
            }
        }
    }

    /// Remembers a series' episode list, written whenever a detail screen resolves one.
    ///
    /// Only for series already in progress or in the library: caching every series a viewer
    /// merely looked at would grow without bound, and none of those can seed a Next Up row.
    func cacheEpisodes(_ episodes: [SeriesEpisodeRef], forContentId contentId: String) {
        guard !episodes.isEmpty else { return }
        let key = "series|\(contentId)"
        guard previewCache[key] != nil || progress.values.contains(where: { $0.contentId == contentId })
        else { return }
        guard seriesEpisodes[contentId] != episodes else { return }
        seriesEpisodes[contentId] = episodes
        episodeFile.save(seriesEpisodes)
    }

    /// Episode stills keyed by video id, so the rail can show the actual episode rather than
    /// the series backdrop when `use_episode_thumbnails_in_cw` is on.
    func cacheEpisodeThumbnail(_ url: String?, forVideoId videoId: String) {
        guard let url = url?.nilIfBlank, episodeThumbnails[videoId] != url else { return }
        episodeThumbnails[videoId] = url
        persistThumbnails()
    }

    // MARK: Library

    func isInLibrary(_ preview: MetaPreview) -> Bool {
        library.contains { $0.id == preview.rowKey }
    }

    func toggleLibrary(_ preview: MetaPreview) {
        if let index = library.firstIndex(where: { $0.id == preview.rowKey }) {
            library.remove(at: index)
            recordDeletion(preview.rowKey)
        } else {
            library.insert(SavedLibraryItem(preview: preview, addedAt: Date()), at: 0)
            cancelDeletion(preview.rowKey)
            cache(preview)
        }
        persistLibrary()
    }

    func removeFromLibrary(_ preview: MetaPreview) {
        library.removeAll { $0.id == preview.rowKey }
        recordDeletion(preview.rowKey)
        persistLibrary()
    }

    func cache(_ preview: MetaPreview) {
        previewCache["\(preview.apiType)|\(preview.id)"] = preview
        persistPreviews()
    }

    func cachedPreview(contentType: String, contentId: String) -> MetaPreview? {
        previewCache["\(contentType)|\(contentId)"]
    }

    // MARK: Sync adoption

    /// Match MDBList's preferred IMDb/TMDB/TVDB IDs to the local metadata identity.
    /// Exact installed IDs win. If more than one distinct title claims an alternate ID,
    /// leave it unresolved rather than associating progress with the wrong title.
    func mdbListPreviewIndex() -> [String: MetaPreview] {
        var result = previewCache
        var ambiguous = Set<String>()
        for preview in previewCache.values {
            for (provider, identifier) in preview.trackingIds
                where ["imdb", "tmdb", "tvdb"].contains(provider) {
                let remoteID = provider == "imdb" ? identifier : "\(provider):\(identifier)"
                let key = "\(preview.apiType)|\(remoteID)"
                guard previewCache[key] == nil, !ambiguous.contains(key) else { continue }
                if let other = result[key], other.id != preview.id {
                    result.removeValue(forKey: key)
                    ambiguous.insert(key)
                } else {
                    result[key] = preview
                }
            }
        }
        return result
    }

    /// Index episode identities just once for a potentially large watched-history snapshot.
    func mdbListEpisodeVideoIndex() -> [String: String] {
        var index: [String: String] = [:]
        for item in progress.values.sorted(by: { $0.updatedAt < $1.updatedAt }) where item.contentType == "series" {
            guard let season = item.season, let episode = item.episode else { continue }
            index[Self.mdbListEpisodeKey(item.contentId, season, episode)] = item.videoId
        }
        for (contentId, episodes) in seriesEpisodes {
            for episode in episodes {
                index[Self.mdbListEpisodeKey(contentId, episode.season, episode.episode)] = episode.videoId
            }
        }
        return index
    }

    nonisolated static func mdbListEpisodeKey(_ contentId: String, _ season: Int, _ episode: Int) -> String {
        "\(contentId)|\(season)|\(episode)"
    }

    nonisolated static func mappedMDBListProgress(
        _ entry: WatchProgress, contentId: String, episodeVideoId: String?
    ) -> WatchProgress {
        var result = entry
        result.contentId = contentId
        if let season = entry.season, let episode = entry.episode, entry.contentType == "series" {
            result.videoId = episodeVideoId ?? "\(contentId):\(season):\(episode)"
        } else {
            result.videoId = contentId
        }
        return result
    }

    /// Applies a row that arrived from the account. Distinct from `record`/`toggleLibrary` so a
    /// pulled row cannot be mistaken for a local action and pushed straight back.
    func adoptProgress(_ incoming: WatchProgress) {
        // A row this device removed must not come back before the deletion has been pushed —
        // the same rule the saved library already follows below, and for the same reason.
        guard !pendingProgressDeletions.contains(incoming.videoId) else { return }
        progress[incoming.videoId] = incoming
        persistProgress()
    }

    /// Adopt a remote history snapshot in one disk write, retaining local newer changes and
    /// unsent deletions. Imported history can contain thousands of episodes.
    @discardableResult
    func adoptProgressBatch(_ incoming: [WatchProgress]) -> Int {
        var count = 0
        let deletions = Set(pendingProgressDeletions)
        // Resolve dated activity first so an undated paused record cannot override a
        // real completion of the same episode in the snapshot.
        for incomingEntry in incoming.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            var entry = incomingEntry
            guard !deletions.contains(entry.videoId) else { continue }
            if entry.updatedAt == .distantPast {
                // An undated remote row should seed a missing resume point once, not
                // become a new viewing event and overwrite local progress every refresh.
                guard progress[entry.videoId] == nil else { continue }
                entry.updatedAt = Date()
            }
            if let current = progress[entry.videoId] {
                guard current.updatedAt < entry.updatedAt else { continue }
                entry = Self.preservingKnownDuration(entry, previous: current)
            }
            progress[entry.videoId] = entry
            count += 1
        }
        if count > 0 { persistProgress() }
        return count
    }

    nonisolated static func preservingKnownDuration(_ incoming: WatchProgress, previous: WatchProgress) -> WatchProgress {
        guard incoming.percentageOnly == true,
              previous.percentageOnly != true,
              previous.durationSeconds.isFinite, previous.durationSeconds > 0 else { return incoming }
        var result = incoming
        result.positionSeconds = incoming.fraction * previous.durationSeconds
        result.durationSeconds = previous.durationSeconds
        result.percentageOnly = false
        return result
    }

    func adoptSavedItem(_ item: SavedLibraryItem) {
        // A row this device deleted must not come back before the deletion has been pushed.
        guard !pendingLibraryDeletions.contains(item.id) else { return }
        if let index = library.firstIndex(where: { $0.id == item.id }) {
            library[index] = item
        } else {
            library.append(item)
        }
        library.sort { $0.addedAt > $1.addedAt }
        previewCache[item.preview.rowKey] = item.preview
        persistLibrary()
        persistPreviews()
    }

    /// `advanced_clear_cw_cache`: drops cached artwork and episode stills. Watch progress and
    /// the saved library are left alone — this clears derived data, not the viewer's history.
    func clearContinueWatchingCache() {
        let keep = Set(library.map(\.preview.rowKey))
        previewCache = previewCache.filter { keep.contains($0.key) }
        episodeThumbnails.removeAll()
        persistPreviews()
        persistThumbnails()
    }

    private func recordDeletion(_ rowKey: String) {
        guard !pendingLibraryDeletions.contains(rowKey) else { return }
        pendingLibraryDeletions.append(rowKey)
        deletionFile.save(pendingLibraryDeletions)
    }

    /// Called once the account has accepted the deletes.
    func clearPendingLibraryDeletions(_ keys: [String]) {
        pendingLibraryDeletions.removeAll { keys.contains($0) }
        deletionFile.save(pendingLibraryDeletions)
    }

    /// A row re-added locally is no longer a pending deletion.
    private func cancelDeletion(_ rowKey: String) {
        guard pendingLibraryDeletions.contains(rowKey) else { return }
        pendingLibraryDeletions.removeAll { $0 == rowKey }
        deletionFile.save(pendingLibraryDeletions)
    }

    private func recordProgressDeletion(_ videoIds: [String]) {
        let fresh = videoIds.filter { !pendingProgressDeletions.contains($0) }
        guard !fresh.isEmpty else { return }
        pendingProgressDeletions.append(contentsOf: fresh)
        progressDeletionFile.save(pendingProgressDeletions)
    }

    /// Called once the account has accepted the deletes.
    func clearPendingProgressDeletions(_ keys: [String]) {
        pendingProgressDeletions.removeAll { keys.contains($0) }
        progressDeletionFile.save(pendingProgressDeletions)
    }

    /// Watching something again — or marking it watched — outranks a removal that has not been
    /// pushed yet. Without this the row would be written locally and then deleted on the account.
    private func cancelProgressDeletion(_ videoId: String) {
        guard pendingProgressDeletions.contains(videoId) else { return }
        pendingProgressDeletions.removeAll { $0 == videoId }
        progressDeletionFile.save(pendingProgressDeletions)
    }

    // MARK: Persistence

    private func persistProgress() {
        progressFile.save(progress)
        refreshTopShelf()
    }

    private func persistLibrary() {
        libraryFile.save(library)
        refreshTopShelf()
    }

    private func persistThumbnails() {
        if episodeThumbnails.count > 600 {
            let keep = Set(progress.keys)
            episodeThumbnails = episodeThumbnails.filter { keep.contains($0.key) }
        }
        thumbnailFile.save(episodeThumbnails)
    }

    private func persistPreviews() {
        // Bound the cache so it cannot grow without limit across long-running installs.
        if previewCache.count > 400 {
            let keep = Set(library.map { "\($0.preview.apiType)|\($0.preview.id)" })
                .union(progress.values.map { "\($0.contentType)|\($0.contentId)" })
            previewCache = previewCache.filter { keep.contains($0.key) }
        }
        previewFile.save(previewCache)
        refreshTopShelf()
    }

    private func refreshTopShelf() {
        TopShelfSnapshotPublisher.publish(progress: progress, previews: previewCache)
    }
}
