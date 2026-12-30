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
        case catalogHTTP(Int)
        case catalogResponseInvalid

        var message: String {
            switch self {
            case .needsTmdbKey:
                return "This folder needs a TMDB API key. Add one in Settings → Integrations."
            case .needsTraktAccount:
                return "This folder needs a connected Trakt account."
            case .addonMissing(let id):
                return "The addon this folder uses is not installed: \(id)."
            case .catalogMissing:
                return "This saved catalog has no usable request ID. Choose a replacement for the source."
            case .requiredGenreMissing:
                return "This catalog requires a genre. Edit its source in Collections settings to choose one."
            case .catalogRequestFailed:
                return "The addon did not return this saved catalog. Retry it or choose its current catalog in the folder editor."
            case .catalogHTTP(let status):
                return "The addon rejected the saved catalog request (HTTP \(status)). You can choose a replacement in the folder editor."
            case .catalogResponseInvalid:
                return "The addon returned an invalid catalog response. Retry or select its current catalog in the folder editor."
            }
        }
    }

    struct Page {
        var items: [MetaPreview] = []
        var unavailable: Unavailable?
        /// False once a page comes back empty, so a rail stops asking for more.
        var hasMore: Bool = false
        /// Stick to the same successful request for subsequent pages; never mix fallback
        /// catalogs into a rail when the selected catalog reaches its end.
        var addonTarget: AddonTarget? = nil
    }

    static func items(
        for source: CollectionSource,
        page: Int,
        skip: Int? = nil,
        addonTarget: AddonTarget? = nil,
        addons: AddonStore,
        settings: AppSettings
    ) async -> Page {
        switch source {
        case .addon(let source):
            return await addonItems(source, page: page, skip: skip, previousTarget: addonTarget, addons: addons)
        case .tmdb(let source):
            return await tmdbItems(source, page: page, settings: settings)
        case .trakt(let source):
            return await traktItems(source, page: page, settings: settings)
        }
    }

    // MARK: Addon catalogues

    // Synced folders may contain an older catalog reference, an uppercase type, a UI
    // display label instead of an ID, or the type suffix within the saved catalog ID.
    // Prefer the installed manifest; a saved wire identity can also refer to a dynamic catalog.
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

    /// Match an imported installation hint only against already enabled local addons.
    /// Never turn a synced URL into a new network destination.
    private static func declaredAddons(_ source: AddonCollectionSource, in addons: [Addon]) -> [Addon] {
        let installed = addons.filter(\.enabled)
        let exact = installed.filter { normalized($0.id) == normalized(source.addonId) }
        let hint = source.addonBaseUrl?.nilIfBlank ?? (source.addonId.contains("://") ? source.addonId : nil)
        let byURL = hint.map { url in
            installed.filter { StremioURL.canonicalize($0.baseUrl) == StremioURL.canonicalize(url) }
        } ?? []
        let family = installed.filter { matchingAddonFamily($0.id, source.addonId) }
        // Prefer the exact configured URL when an existing synced record includes it.
        var seen = Set<String>()
        return (byURL + exact + family).filter { seen.insert($0.baseUrl).inserted }
    }

    private static func withoutGenreSentinel(_ raw: String?) -> String? {
        guard let value = raw?.nilIfBlank, normalized(value) != "none" else { return nil }
        return value
    }

    static func resolveAddonCatalog(
        _ source: AddonCollectionSource,
        in addons: [Addon]
    ) -> (addon: Addon, catalog: CatalogDescriptor)? {
        typealias Match = (addon: Addon, catalog: CatalogDescriptor)
        let installed = addons.filter { $0.enabled }
        let declared = declaredAddons(source, in: installed)
        let exactAddons = declared.filter { normalized($0.id) == normalized(source.addonId) }
        let sameFamily = declared.filter { normalized($0.id) != normalized(source.addonId) }
        let savedId = normalized(source.catalogId)
        let decodedId = normalized(source.catalogId.removingPercentEncoding ?? source.catalogId)
        let bareId = normalized(String(decodedId.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""))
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

            let sameId = catalogs.filter { normalized($0.catalog.id) == savedId || normalized($0.catalog.id) == decodedId }
            let matchingType = sameId.filter { normalized($0.catalog.apiType) == savedType }
            if !matchingType.isEmpty { return matchingType }
            // If a catalog changed type, a unique unchanged ID is still the same catalog.
            // If both types exist, the old reference is ambiguous and must not be guessed.
            if !sameId.isEmpty { return sameId }

            // The Android collection reader explicitly looks up the part before a comma.
            // Keep the original full ID available for the actual request below.
            if bareId != savedId, !bareId.isEmpty {
                let baseMatches = catalogs.filter { normalized($0.catalog.id) == bareId }
                let baseTypeMatches = baseMatches.filter { normalized($0.catalog.apiType) == savedType }
                if !baseTypeMatches.isEmpty { return baseTypeMatches }
                if !baseMatches.isEmpty { return baseMatches }
            }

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
                let addonID = normalized(match.addon.id)
                var aliases = typedAliases(id, type) + typedAliases(id, savedType)
                aliases += ["\(addonID)|\(type)|\(id)", "\(addonID)_\(type)_\(id)"]
                if allowDisplayName {
                    aliases += [name] + typedAliases(name, type) + typedAliases(name, savedType)
                }
                let savedName = source.catalogName.map { normalized(CatalogPresentation.cleanLabel($0)) }
                return aliases.contains(savedId) || aliases.contains(decodedId) || aliases.contains(bareId)
                    || (allowDisplayName && savedName == normalized(CatalogPresentation.cleanLabel(name)))
            }
            let preferred = composite.filter { normalized($0.catalog.apiType) == savedType }
            return !preferred.isEmpty ? preferred : composite
        }

        let localCandidates = candidatesFor(exactAddons, allowDisplayName: true)
        if !localCandidates.isEmpty { return unique(localCandidates) }
        // A stale instance ID can still refer to a catalog on the current installation.
        // Never use a display-name-only match across different manifest IDs.
        if let match = unique(candidatesFor(sameFamily, allowDisplayName: true)) { return match }
        return nil
    }

    /// Android treats "None" as no genre. It is never a display label or an optional
    /// request argument. If a required field only advertises that literal, preserve it
    /// on the wire to satisfy the manifest, but do not show it in the tab title.
    static func effectiveGenre(_ savedGenre: String?, catalog: CatalogDescriptor) -> String? {
        let options = catalog.genreOptions.filter { $0.nilIfBlank != nil }
        let meaningful = options.filter { withoutGenreSentinel($0) != nil }
        if let genre = withoutGenreSentinel(savedGenre) {
            if let option = meaningful.first(where: { normalized($0) == normalized(genre) }) {
                return option
            }
            if normalized(genre) != normalized(catalog.apiType) {
                return genre
            }
        }
        guard catalog.requiresGenre else { return nil }
        let defaultGenre = catalog.extra.first(where: { normalized($0.name) == "genre" })?.defaultValue?.nilIfBlank
        return withoutGenreSentinel(defaultGenre) ?? meaningful.first ?? defaultGenre ?? options.first
    }

    static func browseExtras(for catalog: CatalogDescriptor, savedGenre: String?) -> [(String, String)] {
        var extras = catalog.requiredExtraDefaults.filter { normalized($0.0) != "genre" }
        if let genre = effectiveGenre(savedGenre, catalog: catalog) {
            extras.append(("genre", genre))
        }
        return extras
    }

    static func displayTitle(_ source: AddonCollectionSource, catalog: CatalogDescriptor?) -> String {
        let saved = source.catalogName?.nilIfBlank ?? source.catalogId
        var label = catalog?.name ?? saved
        if catalog == nil, source.catalogName?.nilIfBlank == nil {
            // A raw type-prefixed identity is not a user-facing title.
            let type = source.type.trimmingCharacters(in: .whitespacesAndNewlines)
            for separator in ["|", ":", " · ", " - ", " ", "_", "/"] where !type.isEmpty {
                let prefix = type + separator
                if label.lowercased().hasPrefix(prefix.lowercased()) {
                    let tail = String(label.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty { label = tail }
                    break
                }
            }
        }
        label = CatalogPresentation.cleanLabel(label)
        // The fallback genre is only a wire argument. It was never selected by the
        // viewer, and displaying it turns a Netflix movie catalog into "Action".
        let actualType = catalog?.apiType ?? source.type
        let selected = withoutGenreSentinel(source.genre)
        let explicitGenre: String? = selected.flatMap { value in
            if normalized(value) == normalized(actualType) || normalized(value) == normalized(source.type) {
                return nil
            }
            guard let catalog, !catalog.genreOptions.isEmpty else { return value }
            // Prefer the manifest's capitalization. A stale genre value is not a label.
            return catalog.genreOptions.first { normalized($0) == normalized(value) }
        }
        let suffix = explicitGenre ?? CatalogPresentation.typeSuffix(for: actualType)
        guard let suffix else { return label }
        let lower = normalized(label), end = normalized(suffix)
        if lower == end || [" ", "· ", "• ", ". ", ": ", "| ", "- "].contains(where: { lower.hasSuffix($0 + end) }) {
            return label
        }
        return "\(label) · \(suffix)"
    }

    struct AddonTarget: Sendable {
        let addon: Addon
        let catalog: CatalogDescriptor?
        let type: String
        let catalogId: String
    }

    /// Match live descriptors first. If an installed addon no longer advertises a saved
    /// identity, the Android implementation still requests that exact ID from the installed
    /// addon; it may be a dynamic/configured catalog. Comma variants keep their full wire ID.
    /// Never send a saved URL as a destination and do not guess between unrelated catalogs.
    static func addonTargets(_ source: AddonCollectionSource, in addons: [Addon]) -> [AddonTarget] {
        let declared = declaredAddons(source, in: addons)
        let id = source.catalogId.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = source.type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
        var targets: [AddonTarget] = []
        var seen = Set<String>()
        func append(_ addon: Addon, _ catalog: CatalogDescriptor?, _ type: String, _ id: String) {
            let key = "\(addon.baseUrl)|\(type)|\(id)"
            guard seen.insert(key).inserted else { return }
            targets.append(AddonTarget(addon: addon, catalog: catalog, type: type, catalogId: id))
        }
        let matched = resolveAddonCatalog(source, in: addons)
        if let match = matched {
            // Comma-suffixed identities may encode a server-specific variant. Retain it first,
            // then use the known base descriptor if the variant does not deliver results.
            if id.contains(","), normalized(match.catalog.id) == normalized(String(id.split(separator: ",", maxSplits: 1).first ?? "")) {
                append(match.addon, match.catalog, match.catalog.apiType, id)
            }
            append(match.addon, match.catalog, match.catalog.apiType, match.catalog.id)
        }
        for addon in declared where !type.isEmpty {
            // Prefer the raw saved identity over treating an unlisted catalog as missing.
            append(addon, nil, type, id)
            if let decoded = id.removingPercentEncoding, decoded != id, !decoded.isEmpty {
                append(addon, nil, type, decoded)
            }
            // Some configured catalogs are saved with old composite keys; a comma base
            // fallback remains scoped to the configured addon itself.
            if let base = id.split(separator: ",", maxSplits: 1).first.map(String.init), base != id {
                append(addon, nil, type, base)
            }
        }
        // Android searches other installed addons after failing its declared match. Restrict
        // that compatibility behavior to a single unambiguous exact type-and-ID candidate.
        if matched == nil, !declared.isEmpty, !type.isEmpty {
            let elsewhere = addons.filter(\.enabled).flatMap { addon in
                addon.catalogs.compactMap { catalog -> AddonTarget? in
                    guard normalized(catalog.id) == normalized(id),
                          normalized(catalog.apiType) == normalized(type) else { return nil }
                    return AddonTarget(addon: addon, catalog: catalog, type: catalog.apiType, catalogId: catalog.id)
                }
            }.filter { candidate in !declared.contains { $0.baseUrl == candidate.addon.baseUrl } }
            if elsewhere.count == 1, let candidate = elsewhere.first {
                append(candidate.addon, candidate.catalog, candidate.type, candidate.catalogId)
            }
        }
        return targets
    }

    private static func addonItems(
        _ source: AddonCollectionSource,
        page: Int,
        skip: Int?,
        previousTarget: AddonTarget?,
        addons: AddonStore
    ) async -> Page {
        let targets = previousTarget.map { [$0] } ?? addonTargets(source, in: addons.enabledAddons)
        guard !targets.isEmpty else {
            let installed = !declaredAddons(source, in: addons.enabledAddons).isEmpty
            return Page(unavailable: installed ? .catalogMissing : .addonMissing(source.addonId))
        }
        var firstEmpty: AddonTarget?
        var failure: Unavailable?
        for target in targets {
            if Task.isCancelled { return Page() }
            let declaredPageSize = target.catalog?.pageSize.flatMap { $0 > 0 ? $0 : nil }
            let extras: [(String, String)]
            if let catalog = target.catalog {
                extras = browseExtras(for: catalog, savedGenre: source.genre)
                if catalog.requiresGenre && !extras.contains(where: { normalized($0.0) == "genre" }) {
                    failure = failure ?? .requiredGenreMissing
                    continue
                }
            } else if let genre = withoutGenreSentinel(source.genre), normalized(genre) != normalized(source.type) {
                extras = [("genre", genre)]
            } else {
                extras = []
            }
            let effectiveSkip = max(0, skip ?? ((page - 1) * (declaredPageSize ?? 20)))
            do {
                let items = try await StremioClient.shared.fetchCatalog(
                    addon: target.addon, type: target.type, catalogId: target.catalogId,
                    skip: effectiveSkip, extraArgs: extras
                )
                if !items.isEmpty || previousTarget != nil {
                    return Page(items: items, hasMore: !items.isEmpty, addonTarget: target)
                }
                // Only try alternatives for the first page. A successful but empty response
                // remains a valid empty catalog if no compatible alternative has results.
                firstEmpty = firstEmpty ?? target
            } catch let error as StremioError {
                if Task.isCancelled { return Page() }
                switch error {
                case .http(let status, _): failure = failure ?? .catalogHTTP(status)
                case .decoding: failure = failure ?? .catalogResponseInvalid
                default: failure = failure ?? .catalogRequestFailed
                }
            } catch {
                if Task.isCancelled { return Page() }
                failure = failure ?? .catalogRequestFailed
            }
        }
        if let firstEmpty { return Page(addonTarget: firstEmpty) }
        return Page(unavailable: failure ?? .catalogRequestFailed)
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
