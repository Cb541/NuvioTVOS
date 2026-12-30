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
                return "The saved catalog could not be matched to the installed addon. Refresh your addons and retry this folder."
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

    // Synced folders may contain an older catalog reference, an uppercase type, a UI
    // display label instead of an ID, or the type suffix within the saved catalog ID.
    // Resolve against the installed manifest, never by sending the stale string over the wire.
    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func matchingAddonFamily(_ left: String, _ right: String) -> Bool {
        let a = normalized(left), b = normalized(right)
        if a == b { return true }
        let short = a.count < b.count ? a : b
        let long = a.count < b.count ? b : a
        guard long.hasPrefix(short + ".") else { return false }
        // Some configured installations append a generated instance identifier to the same
        // manifest ID. Do not treat arbitrary namespace prefixes as the same addon.
        let suffix = String(long.dropFirst(short.count + 1))
        return suffix.range(of: #"^[0-9a-f]{6,}(?:-[0-9a-f]+)*$"#, options: .regularExpression) != nil
    }

    static func resolveAddonCatalog(
        _ source: AddonCollectionSource,
        in addons: [Addon]
    ) -> (addon: Addon, catalog: CatalogDescriptor)? {
        typealias Match = (addon: Addon, catalog: CatalogDescriptor)
        let installed = addons.filter { $0.enabled }
        let exactAddons = installed.filter { normalized($0.id) == normalized(source.addonId) }
        let sameFamily = installed.filter {
            normalized($0.id) != normalized(source.addonId) && matchingAddonFamily($0.id, source.addonId)
        }
        let savedId = normalized(source.catalogId)
        let savedType = normalized(source.type)
        guard !savedId.isEmpty else { return nil }

        func unique(_ matches: [Match]) -> Match? {
            // Duplicate configurations of the same catalog have the same manifest ID.
            // Keep the viewer's addon order for those; never guess between different
            // catalogs or different configured addon families.
            let identities = Set(matches.map {
                "\($0.addon.id)|\($0.catalog.descriptorKey)"
            })
            return identities.count == 1 ? matches.first : nil
        }

        func candidatesFor(_ candidates: [Addon], allowDisplayName: Bool) -> [Match] {
            let catalogs: [Match] = candidates.flatMap { addon in
                addon.catalogs.map { (addon: addon, catalog: $0) }
            }
            // Exact wire identity first; retain the existing behavior for duplicate installs.
            let exact = catalogs.filter {
                $0.catalog.id == source.catalogId && $0.catalog.apiType == source.type
            }
            if !exact.isEmpty { return exact }

            let sameId = catalogs.filter { normalized($0.catalog.id) == savedId }
            let matchingType = sameId.filter { normalized($0.catalog.apiType) == savedType }
            if !matchingType.isEmpty { return matchingType }
            // If a catalog changed type, a unique unchanged ID is still the same catalog.
            // If both types exist, the old reference is ambiguous and must not be guessed.
            if !sameId.isEmpty { return sameId }

            // Recognize old composite keys and display labels with a type suffix. Scope
            // this to the same addon and require an unambiguous manifest match.
            let composite = catalogs.filter { match in
                let id = normalized(match.catalog.id)
                let type = normalized(match.catalog.apiType)
                let name = normalized(match.catalog.name)
                // Older sources can also preserve the type in front of the catalog ID
                // or display name rather than behind it. Only match a complete candidate,
                // not a partial title, and keep the unique-match requirement.
                func typedAliases(_ value: String, _ label: String) -> [String] {
                    guard !label.isEmpty else { return [] }
                    return [
                        "\(label)|\(value)", "\(value)|\(label)",
                        "\(label):\(value)", "\(value):\(label)",
                        "\(label): \(value)", "\(value): \(label)",
                        "\(label) : \(value)", "\(value) : \(label)",
                        "\(label)_\(value)", "\(value)_\(label)",
                        "\(label)/\(value)", "\(value)/\(label)",
                        "\(label) \(value)", "\(value) \(label)",
                        "\(label) · \(value)", "\(value) · \(label)",
                        "\(label) • \(value)", "\(value) • \(label)",
                        "\(label) - \(value)", "\(value) - \(label)",
                        "[\(label)] \(value)", "(\(label)) \(value)", "\(value) (\(label))"
                    ]
                }
                var aliases = typedAliases(id, type) + typedAliases(id, savedType)
                if allowDisplayName {
                    aliases += [name] + typedAliases(name, type) + typedAliases(name, savedType)
                }
                return aliases.contains(savedId)
            }
            let preferred = composite.filter { normalized($0.catalog.apiType) == savedType }
            return !preferred.isEmpty ? preferred : composite
        }

        let localCandidates = candidatesFor(exactAddons, allowDisplayName: true)
        if !localCandidates.isEmpty { return unique(localCandidates) }
        // A stale instance ID can still refer to a catalog on the current installation.
        // Never use a display-name-only match across different manifest IDs.
        return unique(candidatesFor(sameFamily, allowDisplayName: false))
    }

    /// Match Discover's default for required genres, including previously saved sources.
    static func effectiveGenre(_ savedGenre: String?, catalog: CatalogDescriptor) -> String? {
        let options = catalog.genreOptions.filter { $0.nilIfBlank != nil }
        if let genre = savedGenre?.nilIfBlank {
            if let option = options.first(where: { normalized($0) == normalized(genre) }) {
                return option
            }
            // An unadvertised type marker is not a genre. Preserve all other explicit
            // filters, including add-ons that accept genres not advertised in the manifest.
            if normalized(genre) != normalized(catalog.apiType)
                && normalized(genre) != "none" {
                return genre
            }
        }
        guard catalog.requiresGenre else { return nil }
        return options.first ?? catalog.extra.first(where: { normalized($0.name) == "genre" })?.defaultValue?.nilIfBlank
    }

    static func browseExtras(for catalog: CatalogDescriptor, savedGenre: String?) -> [(String, String)] {
        var extras = catalog.requiredExtraDefaults.filter { normalized($0.0) != "genre" }
        if let genre = effectiveGenre(savedGenre, catalog: catalog) {
            extras.append(("genre", genre))
        }
        return extras
    }

    private static func addonItems(
        _ source: AddonCollectionSource,
        page: Int,
        skip: Int?,
        addons: AddonStore
    ) async -> Page {
        // Android keys these by manifest id, and so does `Addon.id`, so the two apps agree on
        // what a source points at even though the base URLs differ per installation.
        guard let resolved = resolveAddonCatalog(source, in: addons.enabledAddons) else {
            let installed = addons.enabledAddons.contains { matchingAddonFamily($0.id, source.addonId) }
            return Page(unavailable: installed ? .catalogMissing : .addonMissing(source.addonId))
        }
        let catalog = resolved.catalog
        let declaredPageSize = catalog.pageSize.flatMap { $0 > 0 ? $0 : nil }

        let extras = browseExtras(for: catalog, savedGenre: source.genre)
        if catalog.requiresGenre && !extras.contains(where: { normalized($0.0) == "genre" }) {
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
