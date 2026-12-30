import SwiftUI

// MARK: - Folder card

/// One folder of a collection, as a tile.
///
/// A folder is a saved question rather than a saved answer, so the tile shows what the viewer
/// named it and not what happens to be inside today. Artwork, when there is any, is the cover
/// they chose; otherwise the emoji; otherwise the title carries it alone.
struct CollectionFolderCard: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(\.posterMetrics) private var metrics

    let folder: CollectionFolder
    let focusKey: String
    var focusBinding: FocusState<String?>.Binding?
    /// Home can hide neighboring collection visuals without removing the focusable Button.
    var hideVisuals: Bool = false
    /// Told when this card gains focus, so the screen around it can follow the cursor. Home
    /// uses it to drive the hero; the library grid has nothing above the rail and passes nil.
    var onFocus: (() -> Void)?
    let action: () -> Void
    private var size: CGSize { metrics.collectionSize(for: folder.tileShape) }

    var body: some View {
        Button(action: action) {
            ZStack {
                if let cover = folder.coverImageUrl?.nilIfBlank {
                    RemoteImage(url: cover, contentMode: .fill) { placeholder }
                } else {
                    placeholder
                }

                if !folder.hideTitle {
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.72)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    Text(folder.title)
                        .nuvioText(NuvioTextStyles.cardTitle)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .padding(NuvioTheme.spacing.md)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .opacity(hideVisuals ? 0 : 1)
        }
        .buttonStyle(NuvioCardButtonStyle(cornerRadius: metrics.collectionCornerRadius(for: folder.tileShape), landscape: size.width > size.height))
        .modifier(OptionalCardFocus(binding: focusBinding, key: focusKey))
        .onFocusChange { focused in
            guard focused else { return }
            onFocus?()
        }
        .accessibilityLabel(folder.title)
    }

    /// The emoji, or the folder icon, on the card surface.
    private var placeholder: some View {
        ZStack {
            colors.backgroundCard
            if let emoji = folder.coverEmoji?.nilIfBlank {
                Text(emoji).font(.system(size: size.height * 0.34))
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: NuvioTheme.sizes.icons.lg))
                    .foregroundStyle(colors.textTertiary)
            }
        }
    }
}

/// `.focused()` only binds on the focusable view itself, and the binding is optional here, so
/// applying it conditionally needs a modifier rather than an `if` inside the body.
private struct OptionalCardFocus: ViewModifier {
    let binding: FocusState<String?>.Binding?
    let key: String

    func body(content: Content) -> some View {
        if let binding {
            content.focused(binding, equals: key)
        } else {
            content
        }
    }
}

// MARK: - Rail

/// One collection as a rail of its folders.
struct CollectionRail: View {
    @Environment(\.nuvioColors) private var colors
    @Environment(Router.self) private var router

    let collection: MediaCollection
    var focusBinding: FocusState<String?>.Binding?
    /// Hides this rail's visuals while preserving its focusable cards.
    var hideVisuals: Bool = false
    /// Home's hero follows the cursor onto a folder card the same way it follows a poster —
    /// see `CollectionFolder.heroPreview(in:)` for what a folder puts there.
    var onFocusItem: ((MetaPreview) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: NuvioTheme.components.row.titleBottomSpacing) {
            HStack(spacing: NuvioTheme.spacing.md) {
                Text(collection.title)
                    .nuvioText(NuvioTextStyles.sectionTitle)
                    .foregroundStyle(colors.textPrimary)
                Text("\(collection.folders.count) folder\(collection.folders.count == 1 ? "" : "s")")
                    .nuvioText(NuvioTextStyles.metadata)
                    .foregroundStyle(colors.textSecondary)
                Spacer(minLength: 0)
            }
            .opacity(hideVisuals ? 0 : 1)
            .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: NuvioTheme.components.row.itemSpacing) {
                    ForEach(collection.folders, id: \.id) { folder in
                        CollectionFolderCard(
                            folder: folder,
                            focusKey: "collection-folder#\(collection.id)#\(folder.id)",
                            focusBinding: focusBinding,
                            hideVisuals: hideVisuals,
                            onFocus: onFocusItem.map { report in
                                { report(folder.heroPreview(in: collection)) }
                            }
                        ) {
                            router.push(.collectionFolder(
                                CollectionFolderRequest(collectionId: collection.id, folderId: folder.id)
                            ))
                        }
                    }
                }
                .padding(.horizontal, NuvioTheme.components.row.horizontalPadding)
                .padding(.vertical, NuvioTheme.spacing.sm)
            }
            .scrollClipDisabled()
        }
        .focusSection()
        .clipped()
    }
}
