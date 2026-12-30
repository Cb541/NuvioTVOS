import Foundation

/// Turns a collection source into titles.
///
/// A folder holds queries, not results, so this is where a folder becomes something to look at.
/// One entry point per source kind, all of them paged, and every failure is an empty page rather
/// than a throw — a folder with three sources should show the two that answered.
@MainActor
enum CollectionSourceResolver {
    /// What a source could not deliver, so a folder can say why it is empty instead of just
    /// being empty. A missing key is the common case and the viewer can act on it.
    enum Unavailable: Equatable {
        case needsTmdbKey
        case needsTraktAccount
        case addonMissing(String)
        case catalogMissing
        case requiredGenreMissing
        case catalogRequestFailed

        var message: String {
            switch self {
            case .needsTmdbKey:
                return "This folder needs a TMDB API key. Add one in Settings → Integrations."
            case .needsTraktAccount:
                return "This folder needs a connected Trakt account."
            case .addonMissing(let id):
                return "The addon this folder uses is not installed: \(id)."
            case .catalogMissing:
                return "This catalog is no longer listed by the installed addon. Select it again in Collections settings."
            case .requiredGenreMissing:
                return "This catalog requires a genre. Edit its source in Collections settings to choose one."
            case .catalogRequestFailed:
                return "The addon could not load this catalog. Try opening the folder again."
            }
        }
    }

    struct Page {
        var items: [MetaPreview] = []
        var unavailable: Unavailable?
        /// False once a page comes back empty, so a rail stops asking for more.
        var hasMore: Bool = false
    }

    static func items(
        for source: CollectionSource,
        page: Int,
        skip: Int? = nil,
        addons: AddonStore,
        settings: AppSettings
    ) async -> Page {
        switch source {
        case .addon(let source):
            return await addonItems(source, page: page, skip: skip, addons: addons)
        case .tmdb(let source):
            return await tmdbItems(source, page: page, settings: settings)
        case .trakt(let source):
            return await traktItems(source, page: page, settings: settings)
        }
    }

    // MARK: Addon catalogues

    /// Manifest IDs can be shared by independently configured installations. Match the full
    /// catalog identity, including its raw type, before choosing the installation.
    static func resolveAddonCatalog(
        _ source: AddonCollectionSource,
        in addons: [Addon]
    ) -> (addon: Addon, catalog: CatalogDescriptor)? {
        for addon in addons where addon.enabled && addon.id == source.addonId {
            if let catalog = addon.catalogs.first(where: {
                $0.id == source.catalogId && $0.apiType == source.type
            }) {
                return (addon, catalog)
            }
        }
        return nil
    }

    /// Match Discover's default for required genres, including for previously saved sources.
    static func effectiveGenre(_ savedGenre: String?, catalog: CatalogDescriptor) -> String? {
        if let genre = savedGenre?.nilIfBlank,
           genre.caseInsensitiveCompare("none") != .orderedSame || catalog.genreOptions.contains(genre) {
            return genre
        }
        guard catalog.requiresGenre else { return nil }
        return catalog.genreOptions.first(where: { $0.nilIfBlank != nil })
            ?? catalog.extra.first(where: { $0.name == "genre" })?.defaultValue?.nilIfBlank
    }

    private static func addonItems(
        _ source: AddonCollectionSource,
        page: Int,
        skip: Int?,
        addons: AddonStore
    ) async -> Page {
        // Android keys these by manifest id, and so does `Addon.id`, so the two apps agree on
        // what a source points at even though the base URLs differ per installation.
        guard addons.enabledAddons.contains(where: { $0.id == source.addonId }) else {
            return Page(unavailable: .addonMissing(source.addonId))
        }
        guard let resolved = resolveAddonCatalog(source, in: addons.enabledAddons) else {
            return Page(unavailable: .catalogMissing)
        }
        let catalog = resolved.catalog
        let declaredPageSize = catalog.pageSize.flatMap { $0 > 0 ? $0 : nil }

        var extras: [(String, String)] = []
        if let genre = effectiveGenre(source.genre, catalog: catalog) {
            extras.append(("genre", genre))
        } else if catalog.requiresGenre {
            return Page(unavailable: .requiredGenreMissing)
        }

        let effectiveSkip = max(
            0,
            skip ?? ((page - 1) * (declaredPageSize ?? 20))
        )

        let items: [MetaPreview]
        do {
            items = try await StremioClient.shared.fetchCatalog(
                addon: resolved.addon,
                type: catalog.apiType,
                catalogId: catalog.id,
                skip: effectiveSkip,
                extraArgs: extras
            )
        } catch {
            if Task.isCancelled { return Page() }
            return Page(unavailable: .catalogRequestFailed)
        }

        // Stremio-style pagination follows the actual response size rather than the
        // manifest's declared pageSize. A catalog may declare 50 while returning 20
        // items per request, and those 20 still mean another page can be requested.
        let hasMore = !items.isEmpty

        return Page(items: items, hasMore: hasMore)
    }

    // MARK: TMDB

    private static func tmdbItems(
        _ source: TmdbCollectionSource,
        page: Int,
        settings: AppSettings
    ) async -> Page {
        let key = settings.tmdb.apiKey
        guard !key.isEmpty else { return Page(unavailable: .needsTmdbKey) }
        let language = settings.tmdb.language
        let type = source.mediaType.contentType

        let items: [MetaPreview]
        switch source.sourceType {
        case .discover:
            items = await TMDBClient.shared.discover(
                type: type,
                query: TMDBDiscoverQuery(sortBy: source.sortBy, filters: source.filters),
                page: page,
                apiKey: key,
                language: language
            )
        case .company, .network, .person, .director, .list, .collection:
            guard let tmdbId = source.tmdbId else { return Page() }
            items = await TMDBClient.shared.collectionItems(
                kind: source.sourceType,
                tmdbId: tmdbId,
                type: type,
                sortBy: source.sortBy,
                page: page,
                apiKey: key,
                language: language
            )
        }
        // TMDB pages 20 at a time; a short page is the last one.
        return Page(items: items, hasMore: items.count >= 20)
    }

    // MARK: Trakt

    private static func traktItems(
        _ source: TraktCollectionSource,
        page: Int,
        settings: AppSettings
    ) async -> Page {
        let clientId = settings.tracking.traktClientId
        guard !clientId.isEmpty else { return Page(unavailable: .needsTraktAccount) }

        // A Trakt list is served whole rather than paged, so only the first page has anything.
        guard page <= 1 else { return Page() }
        let items = await TraktClient.shared.listItems(
            listId: source.traktListId,
            type: source.mediaType.contentType,
            sortBy: source.sortBy,
            sortHow: source.sortHow,
            clientId: clientId,
            token: settings.tracking.traktAccessToken.nilIfBlank
        )
        return Page(items: items)
    }
}
