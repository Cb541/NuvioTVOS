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

    func testCustomTypeNotAppendedToDisplayTitle() {
        let descriptor = catalog()
        let example = addon(url: "https://example.invalid", catalogs: [descriptor])
        let presentation = CatalogPresentation(showsTypeSuffix: true)
        XCTAssertEqual(presentation.title(addon: example, descriptor: descriptor), descriptor.name)
        XCTAssertEqual(descriptor.apiType, "custom")
    }
}
