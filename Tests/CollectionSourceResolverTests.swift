import XCTest
@testable import Nuvio

@MainActor
final class CollectionSourceResolverTests: XCTestCase {
    private func catalog(type: String = "custom", required: Bool = false) -> CatalogDescriptor {
        CatalogDescriptor(
            type: ContentType.from(type), rawType: type, id: "shared", name: "Example",
            extra: [CatalogExtra(name: "genre", isRequired: required, options: ["First", "Second"])]
        )
    }

    private func addon(url: String, catalogs: [CatalogDescriptor]) -> Addon {
        Addon(id: "example.addon", name: "Example", displayName: "Example", version: "1.0",
              baseUrl: url, catalogs: catalogs, types: [], rawTypes: [], resources: [])
    }

    func testRequiredGenreDefaultsLikeDiscover() {
        let descriptor = catalog(required: true)
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre(nil, catalog: descriptor), "First")
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre("none", catalog: descriptor), "First")
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre("Second", catalog: descriptor), "Second")
        XCTAssertNil(CollectionSourceResolver.effectiveGenre(nil, catalog: catalog()))
    }

    func testCatalogResolutionMatchesRawTypeAndConfiguredInstallation() {
        let first = addon(url: "https://example.invalid/first", catalogs: [catalog(type: "movie")])
        let second = addon(url: "https://example.invalid/second", catalogs: [catalog()])
        let source = AddonCollectionSource(addonId: "example.addon", type: "custom", catalogId: "shared", genre: nil)
        let found = CollectionSourceResolver.resolveAddonCatalog(source, in: [first, second])
        XCTAssertEqual(found?.addon.baseUrl, second.baseUrl)
        XCTAssertEqual(found?.catalog.apiType, "custom")
        XCTAssertEqual(CollectionSourceResolver.resolveAddonCatalog(source, in: [first])?.catalog.apiType, "movie")
    }

    func testTypePrefixedAndDisplayLabelReferencesResolve() {
        let installed = addon(url: "https://example.invalid", catalogs: [catalog()])
        for savedId in ["custom shared", "custom Example", "custom:shared",
                        "CUSTOM · Example", "shared (custom)", "custom : Example", "custom_shared", " SHARED "] {
            let source = AddonCollectionSource(addonId: "example.addon", type: " CUSTOM ", catalogId: savedId, genre: nil)
            let found = CollectionSourceResolver.resolveAddonCatalog(source, in: [installed])
            XCTAssertEqual(found?.catalog.id, "shared", savedId)
            XCTAssertEqual(found?.catalog.apiType, "custom", savedId)
        }
    }

    func testAmbiguousCatalogIDsAreNotGuessed() {
        let installed = addon(url: "https://example.invalid", catalogs: [catalog(type: "movie"), catalog(type: "series")])
        let source = AddonCollectionSource(addonId: "example.addon", type: "legacy", catalogId: "shared", genre: nil)
        XCTAssertNil(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed]))
    }

    func testStaleConfiguredInstanceCanResolveButUnrelatedAddonCannot() {
        var installed = addon(url: "https://example.invalid", catalogs: [catalog()])
        installed.id = "example.addon.a1234bc-123"
        let source = AddonCollectionSource(addonId: "example.addon", type: "custom", catalogId: "shared", genre: nil)
        XCTAssertEqual(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed])?.addon.id, installed.id)
        installed.id = "example.addon.unrelated"
        XCTAssertNil(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed]))
    }

    func testStaleTypeMarkerIsNotSentAsGenre() {
        XCTAssertNil(CollectionSourceResolver.effectiveGenre("custom", catalog: catalog()))
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre("custom", catalog: catalog(required: true)), "First")
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre(" second ", catalog: catalog(required: true)), "Second")
    }

    func testDynamicCatalogUsesSavedWireIdentityWhenManifestDoesNotListIt() {
        let installed = addon(url: "https://example.invalid", catalogs: [catalog()])
        let source = AddonCollectionSource(addonId: "example.addon", type: "custom", catalogId: "dynamic", genre: "None")
        XCTAssertNil(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed]))
        let targets = CollectionSourceResolver.addonTargets(source, in: [installed])
        XCTAssertEqual(targets.first?.catalogId, "dynamic")
        XCTAssertEqual(targets.first?.type, "custom")
        XCTAssertEqual(targets.first?.addon.baseUrl, installed.baseUrl)
        XCTAssertTrue(CollectionSourceResolver.addonTargets(source, in: []).isEmpty)
    }

    func testCommaVariantUsesExactSavedIDThenCurrentBase() {
        let installed = addon(url: "https://example.invalid", catalogs: [catalog()])
        let source = AddonCollectionSource(addonId: "example.addon", type: "custom", catalogId: "shared,variant", genre: nil)
        XCTAssertEqual(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed])?.catalog.id, "shared")
        let targets = CollectionSourceResolver.addonTargets(source, in: [installed])
        XCTAssertEqual(targets.prefix(2).map(\.catalogId), ["shared,variant", "shared"])
    }

    func testImportedInstallationHintAndCatalogNameAreRecognized() throws {
        var installed = addon(url: "https://example.invalid/instance", catalogs: [catalog()])
        installed.id = "new.addon.id"
        let payload = Data(#"{"provider":"addon","addonId":"old.addon.id","addonBaseUrl":"https://example.invalid/instance/manifest.json","type":"custom","catalogId":"old-id","catalogName":"Example","genre":"None"}"#.utf8)
        let source = try XCTUnwrap(JSONDecoder().decode(CollectionSource.self, from: payload).addonSource)
        XCTAssertEqual(source.catalogName, "Example")
        XCTAssertEqual(CollectionSourceResolver.resolveAddonCatalog(source, in: [installed])?.catalog.id, "shared")
        XCTAssertEqual(CollectionSourceResolver.addonTargets(source, in: [installed]).first?.addon.id, "new.addon.id")
    }

    func testNoneIsNeverDisplayedOrSentForOptionalGenre() {
        var descriptor = catalog()
        descriptor.name = "New on Netflix"
        descriptor.extra = [CatalogExtra(name: "genre", isRequired: false, options: ["None", "Drama"])]
        let source = AddonCollectionSource(addonId: "example.addon", type: "custom", catalogId: "shared", genre: "None")
        XCTAssertNil(CollectionSourceResolver.effectiveGenre("None", catalog: descriptor))
        XCTAssertTrue(CollectionSourceResolver.browseExtras(for: descriptor, savedGenre: "None").isEmpty)
        XCTAssertEqual(CollectionSourceResolver.displayTitle(source, catalog: descriptor), "New on Netflix")
        XCTAssertEqual(CatalogPresentation.cleanLabel("New on Netflix · None"), "New on Netflix")
        XCTAssertEqual(CatalogPresentation.cleanLabel("New on Netflix . None"), "New on Netflix")
        XCTAssertEqual(CatalogPresentation.cleanLabel("And Then There Were None"), "And Then There Were None")
        descriptor.extra = [CatalogExtra(name: "genre", isRequired: true, options: ["None", "Drama"])]
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre(nil, catalog: descriptor), "Drama")
    }

    func testLandscapeCollectionMetricsAreIndependent() {
        var metrics = PosterMetrics.default
        let cover = metrics.collectionSize(for: .landscape)
        let coverRadius = metrics.collectionCornerRadius(for: .landscape)
        metrics.width *= 2
        metrics.height *= 2
        metrics.cornerRadius *= 2
        XCTAssertEqual(metrics.collectionSize(for: .landscape), cover)
        XCTAssertEqual(metrics.collectionCornerRadius(for: .landscape), coverRadius)
        XCTAssertEqual(metrics.collectionSize(for: .poster), metrics.size(for: .poster))
        XCTAssertEqual(metrics.collectionCornerRadius(for: .poster), metrics.cornerRadius)
        XCTAssertNotEqual(metrics.collectionSize(for: .square), metrics.size(for: .square))
        let square = metrics.collectionSize(for: .square)
        let squareRadius = metrics.collectionCornerRadius(for: .square)
        metrics.collectionLandscapeWidth *= 2
        metrics.collectionLandscapeHeight *= 2
        metrics.collectionLandscapeCornerRadius *= 2
        XCTAssertEqual(metrics.collectionSize(for: .square), square)
        XCTAssertEqual(metrics.collectionCornerRadius(for: .square), squareRadius)
        let landscape = metrics.collectionSize(for: .landscape)
        metrics.collectionSquareWidth *= 2
        metrics.collectionSquareHeight *= 2
        metrics.collectionSquareCornerRadius *= 2
        XCTAssertEqual(metrics.collectionSize(for: .landscape), landscape)
    }

    func testCatalogLabelUsesMediaTypeNotFallbackGenre() {
        var descriptor = catalog(type: "movie", required: true)
        descriptor.name = "New on Netflix"
        descriptor.extra = [CatalogExtra(name: "genre", isRequired: true, options: ["Action", "Drama"])]
        var source = AddonCollectionSource(addonId: "example.addon", type: "movie", catalogId: "shared", genre: "None")
        XCTAssertEqual(CollectionSourceResolver.effectiveGenre(source.genre, catalog: descriptor), "Action")
        XCTAssertEqual(CollectionSourceResolver.displayTitle(source, catalog: descriptor), "New on Netflix · Movies")
        source.genre = "drama"
        XCTAssertEqual(CollectionSourceResolver.displayTitle(source, catalog: descriptor), "New on Netflix · Drama")
        source.genre = nil
        descriptor.type = .series
        descriptor.rawType = "series"
        XCTAssertEqual(CollectionSourceResolver.displayTitle(source, catalog: descriptor), "New on Netflix · Series")
        descriptor.name = "New on Netflix · Series"
        XCTAssertEqual(CollectionSourceResolver.displayTitle(source, catalog: descriptor), "New on Netflix · Series")
    }

    func testCatalogIDCannotChangeURLPathOrQuery() {
        let url = StremioURL.catalog(baseUrl: "https://example.invalid?config=1",
                                     type: "custom", catalogId: "one/two#three?four,variant")
        XCTAssertTrue(url.contains("/catalog/custom/one%2Ftwo%23three%3Ffour,variant.json?config=1"))
    }

    func testCustomTypeNotAppendedToDisplayTitle() {
        let descriptor = catalog()
        let example = addon(url: "https://example.invalid", catalogs: [descriptor])
        let presentation = CatalogPresentation(showsTypeSuffix: true)
        XCTAssertEqual(presentation.title(addon: example, descriptor: descriptor), descriptor.name)
        XCTAssertEqual(descriptor.apiType, "custom")
    }
}
