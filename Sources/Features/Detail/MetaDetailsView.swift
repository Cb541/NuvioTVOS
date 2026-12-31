import SwiftUI

/// Port of `MetaDetailsScreen`: full-bleed hero with the action row, then the episodes,
/// cast and L10n.text("detail.more_like_this", fallback: "More like this") sections.
struct MetaDetailsView: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(AddonStore.self) private var addons
    @Environment(MediaServerStore.self) private var mediaServers
    @Environment(LibraryStore.self) private var library
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(PluginStore.self) private var plugins
    @Environment(EpisodeShuffleStore.self) private var shuffle

    let request: DetailRequest

    @Environment(\.shellLeadingInset) private var shellLeadingInset

    /// Owned by the screen rather than the environment: its only state is the outcome of the
    /// last write, which belongs to the title being looked at and should not outlive it.
    @State private var trackingWrites = TrackingWriteService()

    @State private var model = MetaDetailsViewModel()
    @State private var logoFailed = false
    @State private var hasFELEdition = false

    private var felLookupKey: String? {
        guard let meta = model.meta, meta.type == .movie else { return nil }
        return meta.id + "|" + (meta.imdbId ?? "")
    }
    /// The long-press overlay on an episode. Held here rather than on the router because it is
    /// only reachable from this screen and dies with it.
    @State private var episodeOptions: EpisodeOptionsRequest?
    @State private var didSeedSeason = false
    @State private var showsShuffleOptions = false

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                backdrop(
                    size: proxy.size,
                    bleed: shellLeadingInset + proxy.safeAreaInsets.leading
                )

                if model.isLoading && model.meta == nil {
                    NuvioLoadingView(message: L10n.text("detail.loading", fallback: "Loading details…"))
                } else if let meta = model.meta {
                    content(meta: meta, size: proxy.size)
                } else {
                    ErrorStateView(message: model.error ?? L10n.text("detail.unknown_error", fallback: "Unknown error")) {
                        Task {
                            await model.load(request: request, addonStore: addons,
                                             settings: settings, library: library, mediaServers: mediaServers)
                        }
                    }
                }
            }
        }
        .ignoresSafeArea()
        .background(colors.background)
        .customPosterScreen(.details, settings: settings)
        .task {
            shuffle.beginVisit(contentId: request.id)
            await model.load(request: request, addonStore: addons,
                             settings: settings, library: library, mediaServers: mediaServers)
        }
        .task(id: felLookupKey) {
            hasFELEdition = false
            guard let meta = model.meta, meta.type == .movie else { return }
            let known = await FELDatabase.shared.hasKnownEdition(contentID: meta.id, imdbID: meta.imdbId)
            guard !Task.isCancelled, felLookupKey == meta.id + "|" + (meta.imdbId ?? "") else { return }
            hasFELEdition = known
        }
        .onChange(of: model.meta?.id, initial: true) { _, _ in
            seedSeason()
        }
        // The episode list is what lets Continue Watching offer the *next* episode once one is
        // finished, and the rail is drawn before any addon could answer. Cached here rather than
        // fetched there. See `NextUpProjection`.
        .onChange(of: model.meta?.videos.count ?? 0, initial: true) { _, _ in
            guard let meta = model.meta, meta.type == .series else { return }
            library.cacheEpisodes(meta.episodeRefs, forContentId: meta.id)
        }
        .overlay {
            if let request = episodeOptions {
                EpisodeOptionsDialog(
                    request: request,
                    onPlay: { playEpisode($0) },
                    onDismiss: { episodeOptions = nil }
                )
            } else if showsShuffleOptions {
                EpisodeShuffleDialog(
                    contentId: request.id,
                    offering: shuffleOfferingLabel,
                    onDismiss: { showsShuffleOptions = false }
                )
            }
        }
    }

    private var shuffleOfferingLabel: String? {
        guard let meta = model.meta,
              let video = shuffledTarget(meta),
              let season = video.season, let episode = video.episode else { return nil }
        let code = String(format: "S%02dE%02d", season, episode)
        return code + ((video.name ?? video.title)?.nilIfBlank.map { " · " + $0 } ?? "")
    }

    // MARK: Backdrop

    /// Full-bleed for the same reason Home's is: the shell lays every destination out beside the
    /// menu column, so a backdrop that stops at the column leaves a hard vertical seam and a
    /// tenth of the screen of flat grey. `bleed` gives that back — see `bleedingLeading`.
    private func backdrop(size: CGSize, bleed: CGFloat) -> some View {
        ArtworkBackdropView(
            url: model.meta?.backdropUrl ?? request.heroBackdropUrl,
            mode: settings.layout.detailBackgroundMode,
            fullScreen: true,
            size: size,
            bleed: bleed,
            background: colors.background
        )
    }

    // MARK: Content

    private func content(meta: Meta, size: CGSize) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: NuvioTheme.spacing.xxl) {
                hero(meta: meta)
                    .frame(
                        width: size.width * NuvioTheme.layout.detailsHeroWidthFraction,
                        alignment: .bottomLeading
                    )
                    .frame(
                        height: size.height * NuvioTheme.layout.detailsHeroHeightFraction,
                        alignment: .bottomLeading
                    )
                    .padding(.horizontal, NuvioTheme.layout.tvSafeHorizontal)

                if meta.type == .series, !model.seasons.isEmpty {
                    EpisodesSection(
                        model: model,
                        meta: meta,
                        resumeEpisodeId: resumeEpisodeId(meta),
                        onPlay: playEpisode,
                        onLongPress: { episodeOptions = .init(video: $0, meta: meta) }
                    )
                }

                // Every card in this rail hands off to the YouTube app, so with the app absent
                // the whole rail is dead weight — and worse, a section the focus engine has to
                // step over. Drop it rather than draw it.
                if TrailerLauncher.isAvailable, !trailerItems(meta).isEmpty {
                    TrailerSection(trailers: trailerItems(meta))
                }

                if !meta.castMembers.isEmpty {
                    CastSection(members: meta.castMembers)
                }

                if !meta.networks.isEmpty {
                    CompanySection(
                        title: "Networks",
                        companies: meta.networks,
                        contentType: meta.apiType,
                        isNetwork: true
                    )
                }

                if !meta.productionCompanies.isEmpty {
                    CompanySection(
                        title: "Studios",
                        companies: meta.productionCompanies,
                        contentType: meta.apiType,
                        isNetwork: false
                    )
                }

                // Before L10n.text("detail.more_like_this", fallback: "More like this"), because a franchise is a stronger answer to "what do
                // I watch next" than a genre match is.
                if let collection = model.collection {
                    CatalogRowView(
                        title: collection.name,
                        items: collection.items,
                        showsSeeAll: false,
                        backdropExpandEnabled: false,
                        onSelect: { router.openDetail($0) }
                    )
                }

                if !model.moreLikeThis.isEmpty {
                    CatalogRowView(
                        title: L10n.text("detail.more_like_this", fallback: "More like this"),
                        items: model.moreLikeThis,
                        showsSeeAll: false,
                        backdropExpandEnabled: false,
                        onSelect: { router.openDetail($0) }
                    )
                }
            }
            .padding(.bottom, NuvioTheme.spacing.rail.tailPadding)
        }
        .scrollClipDisabled()
    }

    // MARK: Hero

    private func hero(meta: Meta) -> some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.lg) {
            Spacer(minLength: 0)

            if let logo = meta.logo?.nilIfBlank, !logoFailed {
                RemoteImage(url: logo, contentMode: .fit, onFailure: { logoFailed = true }) {
                    Color.clear
                }
                .frame(height: dp(110), alignment: .leading)
                .frame(minWidth: dp(120), maxWidth: dp(320), alignment: .leading)
            } else {
                Text(meta.name)
                    .nuvioText(NuvioTextStyles.display)
                    .foregroundStyle(colors.textPrimary)
                    .lineLimit(2)
            }

            metaRow(meta)

            if settings.layout.detailRatingsVisibility.showsTitleRating,
               let ratings = model.ratings, !ratings.isEmpty {
                RatingsStrip(ratings: ratings)
            }

            if let description = meta.description?.nilIfBlank {
                Text(description)
                    .nuvioText(NuvioTextStyles.bodyCompact)
                    .foregroundStyle(colors.textSecondary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
            }

            if !meta.genres.isEmpty {
                Text(meta.genres.prefix(4).joined(separator: " · "))
                    .nuvioText(NuvioTextStyles.metadata)
                    .foregroundStyle(colors.textTertiary)
            }

            actionRow(meta)
                .padding(.top, NuvioTheme.spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metaRow(_ meta: Meta) -> some View {
        HStack(spacing: NuvioTheme.spacing.md) {
            if settings.layout.detailRatingsVisibility.showsTitleRating, let rating = meta.imdbRating {
                RatingLabel(rating: rating)
            }
            ForEach(metaTokens(meta), id: \.self) { token in
                Text(token)
                    .nuvioText(NuvioTextStyles.metadata)
                    .foregroundStyle(colors.textSecondary)
            }
            if let age = meta.ageRating?.nilIfBlank {
                NuvioBadge(text: age)
            }
            if meta.type == .movie, hasFELEdition {
                NuvioBadge(text: "FEL disc edition", tint: colors.secondary, filled: true)
                    .accessibilityLabel("Known FEL disc edition. Individual sources must still be verified.")
            }
        }
    }

    private func metaTokens(_ meta: Meta) -> [String] {
        var tokens: [String] = []
        if let info = meta.preview().releaseLabel(fullDate: settings.layout.showFullReleaseDate) {
            tokens.append(info)
        }
        if let runtime = meta.runtime?.nilIfBlank { tokens.append(runtime) }
        if let status = meta.status?.nilIfBlank, meta.type == .series { tokens.append(status) }
        if meta.type == .series, !meta.seasons.isEmpty {
            tokens.append("\(meta.seasons.count) season\(meta.seasons.count == 1 ? "" : "s")")
        }
        return tokens
    }

    private func actionRow(_ meta: Meta) -> some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.sm) {
            actionButtons(meta)
            playbackUnavailableBanner(meta)
            trackingWriteBanner
        }
    }

    /// Whether an installed addon, enabled scraper, or inline meta stream can serve what Play
    /// would actually open. Until addon manifests have loaded this deliberately fails open.
    private var availability: PlaybackAvailability {
        let manifests = addons.addons
        return PlaybackAvailability(
            addons: manifests,
            scrapers: plugins.enabledScrapers,
            isLoaded: !manifests.isEmpty
        )
    }

    /// Select the watched season when entering a series, but never override
    /// a season the viewer manually chooses after arrival.
    private func seedSeason() {
        guard !didSeedSeason, let meta = model.meta,
              meta.type == .series, !model.seasons.isEmpty else { return }
        didSeedSeason = true
        // Explicitly played episodes outrank the next-unwatched projection.
        // Next Up alone falls back to S1E1 when Nuvio has no progress because
        // the viewer used the standalone external Apple TV player.
        if let played = library.lastPlayedSeason(
            contentId: meta.id, contentType: meta.apiType
        ), model.seasons.contains(played) {
            model.selectedSeason = played
        } else if let season = nextUpEpisode()?.season,
                  model.seasons.contains(season) {
            model.selectedSeason = season
        }
    }

    private func nextUpEpisode() -> Video? {
        model.nextUpEpisode(library: library,
            threshold: settings.watchedThreshold,
            fromFurthest: settings.layout.nextUpFromFurthestEpisode,
            includeUnaired: settings.layout.showUnairedNextUp)
    }

    private func resumeEpisodeId(_ meta: Meta) -> String? {
        guard meta.type == .series, let episode = nextUpEpisode(),
              episode.season == model.selectedSeason else { return nil }
        return episode.id
    }

    private var isShuffling: Bool {
        shuffle.isShuffling(contentId: request.id,
            type: model.meta?.type ?? .unknown,
            isAvailable: settings.layout.randomEpisodeEnabled)
    }

    private func inProgressEpisode(_ meta: Meta) -> Video? {
        meta.videos.compactMap { video -> (Video, WatchProgress)? in
            guard let progress = library.progress(forVideoId: video.id),
                  progress.fraction > 0.01,
                  !progress.isFinished(threshold: settings.watchedThreshold)
            else { return nil }
            return (video, progress)
        }.max { $0.1.updatedAt < $1.1.updatedAt }?.0
    }

    private func shuffledTarget(_ meta: Meta) -> Video? {
        guard isShuffling else { return nil }
        if let pending = inProgressEpisode(meta) { return pending }
        let watched = Set(meta.watchableEpisodes().filter {
            library.isWatched(videoId: $0.id, threshold: settings.watchedThreshold)
        }.map(\.id))
        return shuffle.episode(
            surface: .detail,
            contentId: request.id,
            videos: meta.watchableEpisodes(includeUnaired: settings.layout.showUnairedNextUp),
            watched: watched,
            includesWatched: shuffle.settings(forContentId: request.id).includesWatched
        )
    }

    private func playTarget(_ meta: Meta) -> Video? {
        guard meta.type == .series else { return nil }
        return (isShuffling ? shuffledTarget(meta) : nil) ?? (!isShuffling ? nextUpEpisode() : nil)
    }

    private func canPlay(_ meta: Meta) -> Bool {
        let target = playTarget(meta)
        return mediaServers.canServe(videoId: target?.id ?? meta.id) || availability.canStream(
            type: meta.apiType,
            videoId: target?.id ?? meta.id,
            video: target
        )
    }

    private func actionButtons(_ meta: Meta) -> some View {
        HStack(spacing: NuvioTheme.spacing.md) {
            Button(action: { play(meta: meta) }) {
                HStack(spacing: NuvioTheme.spacing.sm) {
                    Image(systemName: "play.fill")
                    Text(playLabel(meta))
                }
                .nuvioText(NuvioTextStyles.button)
                .padding(.horizontal, NuvioTheme.spacing.xl)
                .frame(height: NuvioTheme.components.buttonHeight)
            }
            .buttonStyle(NuvioPillButtonStyle(emphasis: .primary))
            // The hero action may be disabled safely because Add to Library remains focusable.
            // Episode cards stay focusable and gate their action separately.
            .disabled(!canPlay(meta))

            if meta.type == .series, settings.layout.randomEpisodeEnabled {
                Button(action: { showsShuffleOptions = true }) {
                    HStack(spacing: NuvioTheme.spacing.sm) {
                        Image(systemName: "shuffle")
                        Text(L10n.text("detail.shuffle", fallback: "Shuffle"))
                    }
                    .nuvioText(NuvioTextStyles.button)
                    .padding(.horizontal, NuvioTheme.spacing.xl)
                    .frame(height: NuvioTheme.components.buttonHeight)
                }
                .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary, selected: isShuffling))
            }

            Button(action: { toggleLibrary(meta) }) {
                HStack(spacing: NuvioTheme.spacing.sm) {
                    Image(systemName: library.isInLibrary(meta.preview()) ? "checkmark" : "plus")
                    Text(library.isInLibrary(meta.preview()) ? L10n.text("detail.in_library", fallback: "In Library") : L10n.text("detail.add_to_library", fallback: "Add to Library"))
                }
                .nuvioText(NuvioTextStyles.button)
                .padding(.horizontal, NuvioTheme.spacing.xl)
                .frame(height: NuvioTheme.components.buttonHeight)
            }
            .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary, selected: library.isInLibrary(meta.preview())))

            if settings.tracking.showMetaComments,
               !settings.tracking.traktClientId.isEmpty,
               let imdbId = meta.imdbId?.nilIfBlank ?? (meta.id.hasPrefix("tt") ? meta.id : nil) {
                Button(action: {
                    router.push(.comments(CommentsRequest(
                        imdbId: imdbId, contentType: meta.apiType, title: meta.name
                    )))
                }) {
                    HStack(spacing: NuvioTheme.spacing.sm) {
                        Image(systemName: "bubble.left.and.bubble.right")
                        Text("Comments")
                    }
                    .nuvioText(NuvioTextStyles.button)
                    .padding(.horizontal, NuvioTheme.spacing.xl)
                    .frame(height: NuvioTheme.components.buttonHeight)
                }
                .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary))
            }

            if settings.layout.detailPageTrailerButtonEnabled, let trailer = trailerYouTubeId(meta) {
                Button(action: { TrailerLauncher.open(youTubeId: trailer) }) {
                    HStack(spacing: NuvioTheme.spacing.sm) {
                        Image(systemName: "film")
                        Text("Trailer")
                    }
                    .nuvioText(NuvioTextStyles.button)
                    .padding(.horizontal, NuvioTheme.spacing.xl)
                    .frame(height: NuvioTheme.components.buttonHeight)
                }
                .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary))
                .disabled(!TrailerLauncher.isAvailable)
            }
        }
    }

    /// Stremio and TMDB both hand back YouTube ids; either source is fine.
    /// Every trailer the metadata carries, addon entries first so their names and languages
    /// survive, then any bare TMDB id that was not already covered.
    private func trailerItems(_ meta: Meta) -> [TrailerItem] {
        var seen = Set<String>()
        var items: [TrailerItem] = []
        for trailer in meta.trailers {
            guard let id = (trailer.ytId?.nilIfBlank ?? trailer.source?.nilIfBlank),
                  seen.insert(id).inserted else { continue }
            items.append(TrailerItem(youTubeId: id, name: trailer.name?.nilIfBlank, kind: trailer.type?.nilIfBlank, language: trailer.lang?.nilIfBlank))
        }
        for id in meta.trailerYtIds {
            guard let id = id.nilIfBlank, seen.insert(id).inserted else { continue }
            items.append(TrailerItem(youTubeId: id, name: nil, kind: nil, language: nil))
        }
        return items
    }

    /// The local store is written immediately — the button must answer the press — and the
    /// tracking account is written after, because a network round trip is not something to make
    /// somebody watch. The banner below is what stops a failed remote write from passing for
    /// success, which is the whole reason this path exists.
    private func toggleLibrary(_ meta: Meta) {
        let preview = meta.preview()
        library.toggleLibrary(preview)
        let added = library.isInLibrary(preview)
        Task { await trackingWrites.library(preview, added: added, settings: settings) }
    }

    /// Explain the disabled Play button instead of making it look broken.
    @ViewBuilder
    private func playbackUnavailableBanner(_ meta: Meta) -> some View {
        if !canPlay(meta) {
            Label(
                L10n.text(
                    "detail.playback_unavailable",
                    fallback: "No enabled addon or scraper can serve streams for this title."
                ),
                systemImage: "exclamationmark.triangle"
            )
            .nuvioText(NuvioTextStyles.bodyCompact)
            .foregroundStyle(colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: dp(620), alignment: .leading)
        }
    }

    /// Only ever shown for a remote failure. A write that went exactly where it was asked to
    /// needs no announcement.
    @ViewBuilder
    private var trackingWriteBanner: some View {
        if case .remoteFailed(let provider, let reason) = trackingWrites.lastResult {
            Label(
                "Saved on this Apple TV only — \(provider.rawValue.capitalized) refused it: \(reason)",
                systemImage: "exclamationmark.icloud"
            )
            .nuvioText(NuvioTextStyles.bodyCompact)
            .foregroundStyle(colors.error)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: dp(620), alignment: .leading)
        }
    }

    private func trailerYouTubeId(_ meta: Meta) -> String? {
        meta.trailerYtIds.first?.nilIfBlank
            ?? meta.trailers.compactMap { $0.ytId?.nilIfBlank ?? $0.source?.nilIfBlank }.first
    }

    private func playLabel(_ meta: Meta) -> String {
        if meta.type == .series {
            guard let target = playTarget(meta),
                  let season = target.season, let episode = target.episode else {
                return isShuffling
                    ? L10n.text("detail.shuffle_exhausted", fallback: "No episodes left")
                    : L10n.text("detail.play", fallback: "Play")
            }
            let code = String(format: "S%02dE%02d", season, episode)
            if isShuffling, inProgressEpisode(meta) == nil {
                return L10n.format("detail.shuffle_play", fallback: "Shuffle %@", code)
            }
            return L10n.format("detail.play_episode", fallback: "Play %@", code)
        }
        if let progress = library.progress(forVideoId: meta.id), progress.fraction > 0.01 {
            return L10n.text("detail.resume", fallback: "Resume")
        }
        return L10n.text("detail.play", fallback: "Play")
    }

    // MARK: Actions

    private func play(meta: Meta) {
        library.cache(meta.preview())
        if meta.type == .series {
            guard let chosen = playTarget(meta) else { return }
            playEpisode(chosen)
        } else {
            router.openStreams(StreamRequest(
                videoId: meta.id,
                contentType: meta.apiType,
                title: meta.name,
                contentId: meta.id,
                contentName: meta.name,
                poster: meta.poster,
                backdrop: meta.backdropUrl,
                logo: meta.logo,
                year: meta.releaseInfo,
                imdbId: meta.imdbId
            ))
        }
    }

    private func playEpisode(_ video: Video) {
        guard let meta = model.meta else { return }
        // Keep the episode rail focusable even when unavailable; only suppress its action.
        guard mediaServers.canServe(videoId: video.id) || availability.canStream(
            type: meta.apiType,
            videoId: video.id,
            video: video
        ) else { return }
        library.cache(meta.preview())
        router.openStreams(streamRequest(for: video, meta: meta))
    }

    private func streamRequest(for video: Video, meta: Meta) -> StreamRequest {
        StreamRequest(
            videoId: video.id,
            contentType: meta.apiType,
            title: meta.name,
            contentId: meta.id,
            contentName: meta.name,
            poster: meta.poster,
            backdrop: video.thumbnail ?? meta.backdropUrl,
            logo: meta.logo,
            season: video.season,
            episode: video.episode,
            episodeName: video.displayTitle,
            year: meta.releaseInfo,
            imdbId: meta.imdbId,
            nextUpVideoId: model.episodeAfter(video)?.id
        )
    }
}

// MARK: - Episodes (port of EpisodesSection)

private struct SeasonPosterCard: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(\.isFocused) private var isFocused

    let season: Int
    let posterURL: String
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.sm) {
            ZStack(alignment: .bottomLeading) {
                RemoteImage(url: posterURL, contentMode: .fill) {
                    colors.background
                }
                .frame(width: dp(180), height: dp(270))
                .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.72)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                Text("Season \(season)")
                    .nuvioText(NuvioTextStyles.cardTitle)
                    .foregroundStyle(.white)
                    .padding(.horizontal, dp(10))
                    .padding(.bottom, dp(10))
            }
            .clipShape(
                RoundedRectangle(
                    cornerRadius: dp(14),
                    style: .continuous
                )
            )
            .overlay {
                CardDepthOverlay(
                    surface: .poster,
                    cornerRadius: dp(14)
                )
            }
        }
        .frame(width: dp(180))
        .scaleEffect(isSelected || isFocused ? 1.05 : 1.0, anchor: .center)
        .animation(NuvioMotion.quickTween, value: isSelected || isFocused)
    }
}

struct EpisodesSection: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(LibraryStore.self) private var library
    @Environment(AppSettings.self) private var settings

    let model: MetaDetailsViewModel
    let meta: Meta
    let resumeEpisodeId: String?
    let onPlay: (Video) -> Void
    let onLongPress: (Video) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.lg) {
            if model.seasons.count > 1 {
                Text("Seasons")
                    .nuvioText(NuvioTextStyles.sectionTitle)
                    .foregroundStyle(colors.textPrimary)
                    .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

                let posterSeasons = model.seasons.filter {
                    model.seasonPosters[$0]?.nilIfBlank != nil
                }
                let missingPosterSeasons = model.seasons.filter {
                    model.seasonPosters[$0]?.nilIfBlank == nil
                }

                if settings.layout.detailSeasonPostersEnabled && !posterSeasons.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: NuvioTheme.components.row.itemSpacing) {
                            ForEach(posterSeasons, id: \.self) { season in
                                if let posterURL = model.seasonPosters[season]?.nilIfBlank {
                                    Button {
                                        model.selectedSeason = season
                                        Task {
                                            await model.enrichEpisodes(
                                                season: season,
                                                settings: settings
                                            )
                                        }
                                    } label: {
                                        SeasonPosterCard(
                                            season: season,
                                            posterURL: posterURL,
                                            isSelected: model.selectedSeason == season
                                        )
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                        .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                    }
                    .scrollClipDisabled()
                    .focusSection()

                    if !missingPosterSeasons.isEmpty {
                        ChipRow(title: "Other Seasons") {
                            ForEach(missingPosterSeasons, id: \.self) { season in
                                NuvioChip(
                                    label: "Season \(season)",
                                    isSelected: model.selectedSeason == season,
                                    action: {
                                        model.selectedSeason = season
                                        Task {
                                            await model.enrichEpisodes(
                                                season: season,
                                                settings: settings
                                            )
                                        }
                                    }
                                )
                            }
                        }
                    }
                } else {
                    ChipRow(title: "Season") {
                        ForEach(model.seasons, id: \.self) { season in
                            NuvioChip(
                                label: "Season \(season)",
                                isSelected: model.selectedSeason == season,
                                action: {
                                    model.selectedSeason = season
                                    Task {
                                        await model.enrichEpisodes(
                                            season: season,
                                            settings: settings
                                        )
                                    }
                                }
                            )
                        }
                    }
                }
            }

            Text("Episodes")
                .nuvioText(NuvioTextStyles.sectionTitle)
                .foregroundStyle(colors.textPrimary)
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: NuvioTheme.components.row.itemSpacing) {
                        ForEach(model.episodes) { episode in
                        EpisodeCard(
                            video: episode,
                            fallbackImage: meta.backdropUrl,
                            isWatched: library.isWatched(
                                videoId: episode.id,
                                threshold: settings.watchedThreshold
                            ),
                            progress: library.progress(forVideoId: episode.id)?.fraction ?? 0,
                            blursUnwatched: settings.layout.blurUnwatchedEpisodes,
                            showsRating: settings.layout.detailRatingsVisibility.showsEpisodeRating(
                                isWatched: library.isWatched(
                                    videoId: episode.id,
                                    threshold: settings.watchedThreshold
                                )
                            ),
                            action: { onPlay(episode) },
                            onLongPress: { onLongPress(episode) }
                        )
                        .id(episode.id)
                    }
                }
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.sm)
            }
                .scrollClipDisabled()
                .onChange(of: resumeEpisodeId, initial: true) { _, id in
                    scrollToResume(id, within: model.episodes, proxy: scroller)
                }
                .onChange(of: model.episodes.map(\.id)) { _, _ in
                    scrollToResume(resumeEpisodeId, within: model.episodes, proxy: scroller)
                }
            }
        }
        .focusSection()
        // Cache the stills so the Continue Watching rail can show the episode the viewer
        // stopped on rather than the series backdrop.
        .onChange(of: model.episodes, initial: true) { _, episodes in
            for episode in episodes {
                library.cacheEpisodeThumbnail(episode.thumbnail, forVideoId: episode.id)
            }
        }
        // TMDB carries episode titles and stills for the seasons whose addon returned neither.
        // Fetched per season on selection rather than all at once: a long-running series would
        // otherwise mean twenty requests to fill a rail the viewer never scrolls to.
        .task(id: model.selectedSeason) {
            await model.enrichEpisodes(season: model.selectedSeason, settings: settings)
        }
    }

    private func scrollToResume(_ id: String?, within videos: [Video],
                                proxy: ScrollViewProxy) {
        guard let id, videos.contains(where: { $0.id == id }) else { return }
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.23)) {
                proxy.scrollTo(id, anchor: .leading)
            }
        }
    }
}

// MARK: - Trailers (port of TrailerSection)

struct TrailerItem: Identifiable, Hashable {
    let youTubeId: String
    let name: String?
    let kind: String?
    let language: String?

    var id: String { youTubeId }

    var title: String { name ?? kind?.capitalized ?? L10n.text("detail.trailer") }

    var subtitle: String? {
        [kind?.capitalized, language?.uppercased()].compactMap { $0 }.joined(separator: " • ").nilIfBlank
    }

    /// YouTube serves a still for any video id at a stable path, so a trailer row needs no
    /// extra metadata request to have artwork.
    var thumbnailURL: String {
        let id = TrailerLauncher.videoId(from: youTubeId) ?? youTubeId
        return "https://img.youtube.com/vi/\(id)/hqdefault.jpg"
    }
}

/// The landscape trailer rail from the Android detail screen.
///
/// The cards hand off to the YouTube app rather than playing in place: the ids are YouTube
/// watch ids and AVFoundation has no way to turn one into a stream. Android resolves them
/// through its own InnerTube extractor, which is the piece that would have to be ported for
/// playback to happen on this screen.
struct TrailerSection: View {
    @Environment(\.nuvioColors) private var colors
    let trailers: [TrailerItem]

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.lg) {
            Text(L10n.text("detail.trailers"))
                .nuvioText(NuvioTextStyles.sectionTitle)
                .foregroundStyle(colors.textPrimary)
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: NuvioTheme.spacing.lg) {
                    ForEach(trailers) { trailer in
                        TrailerCard(trailer: trailer)
                    }
                }
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.sm)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

private struct TrailerCard: View {
    @Environment(\.nuvioColors) private var colors
    let trailer: TrailerItem

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.sm) {
            Button(action: { TrailerLauncher.open(youTubeId: trailer.youTubeId) }) {
                ZStack {
                    RemoteImage(url: trailer.thumbnailURL, contentMode: .fill) {
                        colors.backgroundCard
                    }
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: NuvioTheme.sizes.icons.xl))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.6), radius: dp(4))
                }
                .frame(width: dp(260), height: dp(146))
                .clipped()
            }
            .buttonStyle(NuvioCardButtonStyle(cornerRadius: NuvioTheme.spacing.md, landscape: true))

            Text(trailer.title)
                .nuvioText(NuvioTextStyles.metadata)
                .foregroundStyle(colors.textPrimary)
                .lineLimit(1)
            if let subtitle = trailer.subtitle {
                Text(subtitle)
                    .nuvioText(NuvioTypography.labelSmall)
                    .foregroundStyle(colors.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(width: dp(260), alignment: .leading)
    }
}

// MARK: - Cast (port of CastSection)

struct CastSection: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(Router.self) private var router
    let members: [MetaCastMember]

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.lg) {
            Text("Cast")
                .nuvioText(NuvioTextStyles.sectionTitle)
                .foregroundStyle(colors.textPrimary)
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: NuvioTheme.spacing.lg) {
                    ForEach(members.prefix(24)) { member in
                        CastMemberCard(member: member) {
                            // Only TMDB-sourced members carry an id, and the detail screen is
                            // entirely TMDB-backed — a plain addon credit has nowhere to go.
                            guard let tmdbId = member.tmdbId else { return }
                            router.push(.castMember(CastRequest(
                                tmdbId: tmdbId, name: member.name, photo: member.photo
                            )))
                        }
                    }
                }
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.sm)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

private struct CastMemberCard: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(\.cardDepth) private var depth

    let member: MetaCastMember
    let action: () -> Void

    @State private var isFocused = false

    private var isNavigable: Bool { member.tmdbId != nil }

    var body: some View {
        VStack(spacing: NuvioTheme.spacing.sm) {
            Button(action: action) {
                RemoteImage(url: member.photo, contentMode: .fill) {
                    ZStack {
                        colors.backgroundCard
                        Image(systemName: "person.fill")
                            .font(.system(size: NuvioTheme.sizes.icons.xl))
                            .foregroundStyle(colors.textTertiary)
                    }
                }
                .frame(width: NuvioTheme.sizes.avatars.xl, height: NuvioTheme.sizes.avatars.xl)
                .background(colors.backgroundCard)
                .cardDepth(.cast, cornerRadius: NuvioTheme.sizes.avatars.xl / 2)
            }
            .buttonStyle(NuvioCardButtonStyle(cornerRadius: NuvioTheme.sizes.avatars.xl / 2, allowsSoftLift: false))
            .onFocusChange { isFocused = $0 }
            // Credits keep their focus even with nowhere to go. Disabling them looks harmless
            // one card at a time, but an addon that supplies no TMDB ids — Cinemeta, for one —
            // disables every card in the row at once, and a row with nothing focusable in it is
            // a row the focus engine steps straight over: pressing Down past the episodes
            // landed on More like this and the cast could be seen but never reached. Select on
            // a credit with no id is already a no-op in `action`.

            Text(member.name)
                .nuvioText(NuvioTextStyles.metadata)
                .foregroundStyle(colors.textPrimary)
                .lineLimit(1)

            if let character = member.character?.nilIfBlank {
                Text(character)
                    .nuvioText(NuvioTypography.labelSmall)
                    .foregroundStyle(colors.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(width: dp(140))
    }
}

// MARK: - Networks & studios

/// Logos from the TMDB enrichment, each opening that entity's catalogue.
struct CompanySection: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(Router.self) private var router

    let title: String
    let companies: [MetaCompany]
    let contentType: String
    /// Networks and production companies are different TMDB `discover` filters.
    let isNetwork: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.lg) {
            Text(title)
                .nuvioText(NuvioTextStyles.sectionTitle)
                .foregroundStyle(colors.textPrimary)
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: NuvioTheme.spacing.lg) {
                    ForEach(companies) { company in
                        CompanyCard(company: company) {
                            guard let tmdbId = company.tmdbId else { return }
                            router.push(.tmdbBrowse(TMDBBrowseRequest(
                                entity: isNetwork ? .network(tmdbId) : .company(tmdbId),
                                title: company.name,
                                contentType: contentType,
                                logo: company.logo
                            )))
                        }
                    }
                }
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.sm)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

private struct CompanyCard: View {
    @Environment(\.nuvioColors) private var colors

    let company: MetaCompany
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: NuvioTheme.spacing.sm) {
                if let logo = company.logo?.nilIfBlank {
                    RemoteImage(url: logo, contentMode: .fit) { Color.clear }
                        .frame(height: dp(44))
                        .padding(.horizontal, NuvioTheme.spacing.md)
                } else {
                    Text(company.name)
                        .nuvioText(NuvioTextStyles.cardTitle)
                        .foregroundStyle(colors.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, NuvioTheme.spacing.md)
                }
            }
            .frame(width: dp(180), height: dp(90))
            .background(colors.standardBackgroundCard)
        }
        .buttonStyle(NuvioCardButtonStyle(cornerRadius: NuvioTheme.radii.md))
        .disabled(company.tmdbId == nil)
    }
}
