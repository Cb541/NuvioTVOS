import SwiftUI
import Observation

/// Port of `DiscoverScreen` / `SearchDiscoverSection`: browse every catalog an addon exposes,
/// filtered by type and genre, rather than only the ones flagged for the home screen.
@Observable
@MainActor
final class DiscoverViewModel {
    var selectedType: ContentType = .movie
    var selectedGenre: String?
    /// Applied to the grid so "hide unreleased" reaches Discover too, not only Home.
    var presentation: CatalogPresentation = .default {
        didSet { items = presentation.filter(rawItems) }
    }
    private(set) var rawItems: [MetaPreview] = []
    private(set) var items: [MetaPreview] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var reachedEnd = false
    private(set) var error: String?
    private(set) var selection: (addon: Addon, catalog: CatalogDescriptor)?

    private let client: StremioClient
    private var loadTask: Task<Void, Never>?
    private var pageTask: Task<Void, Never>?

    init(client: StremioClient = .shared) {
        self.client = client
    }

    func availableTypes(_ addonStore: AddonStore) -> [ContentType] {
        var seen: [ContentType] = []
        for entry in addonStore.allCatalogs where !seen.contains(entry.catalog.type) {
            seen.append(entry.catalog.type)
        }
        return seen.isEmpty ? [.movie, .series] : seen
    }

    func catalogs(_ addonStore: AddonStore) -> [(addon: Addon, catalog: CatalogDescriptor)] {
        addonStore.allCatalogs.filter { $0.catalog.type == selectedType }
    }

    func select(_ entry: (addon: Addon, catalog: CatalogDescriptor), addonStore: AddonStore) {
        selection = entry
        selectedGenre = nil
        load()
    }

    func ensureSelection(_ addonStore: AddonStore) {
        let available = catalogs(addonStore)
        let stillValid = selection.map { current in
            available.contains { $0.addon.baseUrl == current.addon.baseUrl && $0.catalog.id == current.catalog.id }
        } ?? false
        guard !stillValid, let first = available.first else { return }
        selection = first
        selectedGenre = nil
        load()
    }

    func load() {
        guard let selection else { return }
        loadTask?.cancel()
        pageTask?.cancel()
        isLoadingMore = false
        loadTask = Task {
            isLoading = true
            reachedEnd = false
            defer { isLoading = false }
            var extras: [(String, String)] = []
            if let genre = selectedGenre { extras.append(("genre", genre)) }
            else if selection.catalog.requiresGenre, let first = selection.catalog.genreOptions.first {
                extras.append(("genre", first))
            }
            do {
                let result = try await client.fetchCatalog(
                    addon: selection.addon,
                    type: selection.catalog.apiType,
                    catalogId: selection.catalog.id,
                    extraArgs: extras
                )
                guard !Task.isCancelled else { return }
                rawItems = result
                items = presentation.filter(result)
                error = result.isEmpty ? "This catalog returned no items." : nil
            } catch {
                guard !Task.isCancelled else { return }
                rawItems = []
                items = []
                self.error = error.localizedDescription
            }
        }
    }

    func loadMore() {
        guard !isLoading, !isLoadingMore, !reachedEnd, let selection else { return }
        let selectionKey = "\(selection.addon.baseUrl)#\(selection.catalog.descriptorKey)#\(selectedGenre ?? "")"
        isLoadingMore = true
        pageTask = Task {
            defer {
                if !Task.isCancelled { isLoadingMore = false }
            }
            var extras: [(String, String)] = []
            if let genre = selectedGenre { extras.append(("genre", genre)) }
            else if selection.catalog.requiresGenre, let first = selection.catalog.genreOptions.first {
                extras.append(("genre", first))
            }
            do {
                let page = try await client.fetchCatalog(
                    addon: selection.addon,
                    type: selection.catalog.apiType,
                    catalogId: selection.catalog.id,
                    skip: rawItems.count,
                    extraArgs: extras
                )
                let currentKey = self.selection.map {
                    "\($0.addon.baseUrl)#\($0.catalog.descriptorKey)#\(self.selectedGenre ?? "")"
                }
                guard !Task.isCancelled, currentKey == selectionKey else { return }
                let existing = Set(rawItems.map(\.rowKey))
                let additions = page.filter { !existing.contains($0.rowKey) }
                if additions.isEmpty {
                    reachedEnd = true
                } else {
                    rawItems.append(contentsOf: additions)
                    items = presentation.filter(rawItems)
                }
            } catch {
                guard !Task.isCancelled else { return }
                reachedEnd = true
                self.error = error.localizedDescription
            }
        }
    }
}

/// The standalone Discover destination — the browser plus its own screen title.
struct DiscoverView: View {
    @Environment(\.nuvioColors) private var colors

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: NuvioTheme.spacing.xl) {
                Text(L10n.text("navigation.discover"))
                    .nuvioText(NuvioTextStyles.display)
                    .foregroundStyle(colors.textPrimary)
                    .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

                DiscoverBrowser()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, NuvioTheme.layout.tvSafeVertical)
            .padding(.bottom, NuvioTheme.spacing.rail.tailPadding)
        }
        .scrollClipDisabled()
        .background(colors.background)
    }
}

/// Chips plus grid, without the screen chrome — Search embeds this when the viewer moved
/// Discover into the Search tab.
struct DiscoverBrowser: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(\.posterMetrics) private var metrics
    @Environment(AddonStore.self) private var addons
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var model = DiscoverViewModel()
    @State private var felList: FELDatabaseList?
    @State private var felMovies: [FELDatabaseMovie] = []
    @State private var felLoading = false
    @State private var felError: String?
    @State private var felLimit = 60
    @State private var felRefresh = UUID()
    @State private var felRetryRequested = false

    private var felTaskID: String { (felList?.rawValue ?? "") + "|" + felRefresh.uuidString }

    private var columns: [GridItem] { metrics.gridColumns() }

    /// Exact width occupied by the fixed poster columns, including inter-column spacing.
    /// Discover centers this width as a unit instead of pinning the columns to the leading edge.
    private var gridItemWidth: CGFloat {
        metrics.size(for: metrics.resolvedShape(for: .poster)).width
    }

    private var gridColumnSpacing: CGFloat {
        NuvioTheme.components.row.itemSpacing
    }

    private var gridContentWidth: CGFloat {
        guard !columns.isEmpty else { return 0 }
        return CGFloat(columns.count) * gridItemWidth
            + CGFloat(max(columns.count - 1, 0)) * gridColumnSpacing
    }

    var body: some View {
        posterScopedContent.customPosterScreen(.home, settings: settings)
    }

    @ViewBuilder private var posterScopedContent: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.xl) {
            typeChips
            if felList != nil {
                felCatalogChips
                felGrid
            } else {
                catalogChips
                genreChips
                grid
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.ensureSelection(addons) }
        .onChange(of: model.selectedType) { _, _ in model.ensureSelection(addons) }
        .task(id: felTaskID) { await loadFELMovies() }
        .onChange(of: settings.catalogPresentation, initial: true) { _, presentation in
            model.presentation = presentation
        }
    }

    private var typeChips: some View {
        ChipRow(title: "Type", centerContent: true) {
            ForEach(model.availableTypes(addons), id: \.self) { type in
                NuvioChip(
                    label: type.displayName,
                    isSelected: felList == nil && model.selectedType == type,
                    action: {
                        felList = nil
                        model.selectedType = type
                        model.ensureSelection(addons)
                    }
                )
            }
            NuvioChip(label: "FEL Database", isSelected: felList != nil) {
                if felList == nil { felList = .latest }
            }
        }
    }

    private var felCatalogChips: some View {
        ChipRow(title: "FEL disc editions", centerContent: true) {
            ForEach(FELDatabaseList.browseLists, id: \.self) { list in
                NuvioChip(label: list.label, isSelected: felList == list) {
                    if felList != list { felList = list }
                }
            }
        }
    }

    private func loadFELMovies() async {
        guard let list = felList else { return }
        felLoading = true
        felMovies = []
        felError = nil
        felLimit = 60
        do {
            let refresh = felRetryRequested
            felRetryRequested = false
            let movies = try await FELDatabase.shared.movies(list, forceRefresh: refresh)
            guard !Task.isCancelled, felList == list else { return }
            felMovies = movies
            felLoading = false
        } catch {
            guard !Task.isCancelled, felList == list else { return }
            felLoading = false
            felError = "The community FEL database is temporarily unavailable."
        }
    }

    @ViewBuilder private var felGrid: some View {
        Text("Community-reported UHD disc editions · Appz4Fun / delosdinh. Actual files still require FEL verification.")
            .nuvioText(NuvioTextStyles.metadata)
            .foregroundStyle(colors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
        if felLoading {
            PosterSkeletonRow(showsTitle: false)
        } else if let felError {
            EmptyStateView(systemImage: "exclamationmark.circle", title: "FEL database unavailable", message: felError)
                .frame(height: dp(200))
            HStack {
                Spacer()
                NuvioChip(label: "Retry", isSelected: false) {
                    felRetryRequested = true
                    felRefresh = UUID()
                }
                Spacer()
            }
        } else if felMovies.isEmpty {
            EmptyStateView(systemImage: "film", title: "No editions listed",
                           message: felList == .upcoming ? "No upcoming FEL discs are listed right now." : "The FEL list is empty.")
                .frame(height: dp(300))
        } else {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                LazyVGrid(columns: columns, alignment: .leading, spacing: NuvioTheme.spacing.xl) {
                    ForEach(Array(felMovies.prefix(felLimit).enumerated()), id: \.element.id) { index, movie in
                        let item = MetaPreview(id: movie.id, type: .movie, rawType: "movie",
                            name: movie.title, poster: movie.poster,
                            releaseInfo: movie.releaseYear.map { String($0) }, imdbId: movie.imdbID)
                        ContentCard(item: item, allowsBackdropExpand: false, onFocus: { _ in
                            if index >= felLimit - 14 { felLimit = min(felMovies.count, felLimit + 60) }
                        }, action: { router.openDetail(item) })
                    }
                }
                .frame(width: gridContentWidth, alignment: .leading)
                Spacer(minLength: 0)
            }
            .frame(width: NuvioTheme.layout.screenWidth, alignment: .center)
        }
    }

    private var catalogChips: some View {
        ChipRow(title: "Catalog", centerContent: true) {
            ForEach(model.catalogs(addons), id: \.catalog.descriptorKey) { entry in
                NuvioChip(
                    label: CatalogPresentation.cleanLabel("\(CatalogPresentation.cleanLabel(entry.catalog.name)) · \(entry.addon.displayName)"),
                    isSelected: model.selection?.catalog.descriptorKey == entry.catalog.descriptorKey
                        && model.selection?.addon.baseUrl == entry.addon.baseUrl,
                    action: { model.select(entry, addonStore: addons) }
                )
            }
        }
    }

    @ViewBuilder
    private var genreChips: some View {
        let genres = model.selection?.catalog.genreOptions ?? []
        if !genres.isEmpty {
            ChipRow(title: "Genre", centerContent: true) {
                NuvioChip(
                    label: "All",
                    isSelected: model.selectedGenre == nil,
                    action: {
                        model.selectedGenre = nil
                        model.load()
                    }
                )
                ForEach(genres, id: \.self) { genre in
                    NuvioChip(
                        label: genre,
                        isSelected: model.selectedGenre == genre,
                        action: {
                            model.selectedGenre = genre
                            model.load()
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var grid: some View {
        if model.isLoading && model.items.isEmpty {
            PosterSkeletonRow(showsTitle: false)
        } else if model.items.isEmpty {
            EmptyStateView(
                systemImage: "square.grid.2x2",
                title: L10n.text("cast.empty", fallback: "Nothing here"),
                message: model.error ?? L10n.text("discover.pick_catalog", fallback: "Pick a catalog to browse.")
            )
            .frame(height: dp(300))
        } else {
            HStack(spacing: 0) {
                Spacer(minLength: 0)

                LazyVGrid(columns: columns, alignment: .leading, spacing: NuvioTheme.spacing.xl) {
                    ForEach(Array(model.items.enumerated()), id: \.element.rowKey) { index, item in
                        ContentCard(
                            item: item,
                            allowsBackdropExpand: false,
                            onFocus: { _ in
                                if index >= model.items.count - 14 { model.loadMore() }
                            },
                            action: { router.openDetail(item) }
                        )
                    }
                }
                .frame(width: gridContentWidth, alignment: .leading)

                Spacer(minLength: 0)
            }
            .frame(
                width: NuvioTheme.layout.screenWidth,
                alignment: .center
            )


            if model.isLoadingMore {
                ProgressView()
                    .tint(colors.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - Chips

struct ChipRow<Content: View>: View {
    @Environment(\.nuvioColors) private var colors
    let title: String
    var centerContent: Bool = false
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.sm) {
            Text(title.uppercased())
                .nuvioText(NuvioTextStyles.badge)
                .foregroundStyle(colors.textTertiary)
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: NuvioTheme.spacing.sm) {
                    if centerContent {
                        Spacer(minLength: 0)
                    }

                    content

                    if centerContent {
                        Spacer(minLength: 0)
                    }
                }
                .frame(
                    minWidth: centerContent
                        ? NuvioTheme.layout.screenWidth
                            - (NuvioTheme.components.row.horizontalPadding * 2)
                        : 0,
                    alignment: .center
                )
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.xs)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

struct NuvioChip: View {
    let label: String
    var isSelected: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .nuvioText(NuvioTextStyles.tab)
                .lineLimit(1)
                .padding(.horizontal, NuvioTheme.spacing.lg)
                .frame(height: NuvioTheme.components.chipHeight * 1.4)
        }
        .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary, selected: isSelected))
    }
}
