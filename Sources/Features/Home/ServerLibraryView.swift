import SwiftUI

struct ServerLibraryRequest: Hashable {
    let connectionId: String
    let libraryId: String
    let title: String
}

/// Browse the complete selected personal library, not just the first home shelf.
struct ServerLibraryView: View {
    @Environment(MediaServerStore.self) private var servers
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @Environment(\.nuvioColors) private var colors
    @Environment(\.posterMetrics) private var metrics
    let request: ServerLibraryRequest
    @State private var items: [MetaPreview] = []
    @State private var offset = 0
    @State private var loading = false
    @State private var hasMore = true
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: NuvioTheme.spacing.xl) {
                Text(request.title)
                    .nuvioText(NuvioTypography.headlineLarge)
                    .foregroundStyle(colors.textPrimary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.size(for: .poster).width), spacing: NuvioTheme.spacing.lg)], spacing: NuvioTheme.spacing.xl) {
                    ForEach(items, id: \.rowKey) { item in
                        ContentCard(item: item, allowsBackdropExpand: false, forcePortrait: true) {
                            router.openDetail(item)
                        }
                    }
                }
                if loading { ProgressView() }
                if let failure {
                    Text(failure).foregroundStyle(colors.textSecondary)
                } else if items.isEmpty && !loading && !hasMore {
                    Text("This library is empty.").foregroundStyle(colors.textSecondary)
                }
                if hasMore && !loading {
                    Button(failure == nil ? "Load more" : "Try again") { Task { await loadNext() } }
                        .buttonStyle(NuvioPillButtonStyle(emphasis: .secondary))
                }
            }
            .padding(NuvioTheme.layout.tvSafeHorizontal)
        }
        .customPosterScreen(.home, settings: settings)
        .background(colors.background)
        .task { if items.isEmpty { await loadNext() } }
    }

    @MainActor private func loadNext() async {
        guard !loading, hasMore else { return }
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let page = try await servers.libraryPage(connectionId: request.connectionId,
                                                     libraryId: request.libraryId, start: offset)
            guard !Task.isCancelled else { return }
            var seen = Set(items.map(\.rowKey))
            items += page.items.map(\.preview).filter { seen.insert($0.rowKey).inserted }
            offset += page.items.count
            hasMore = !page.items.isEmpty && (page.totalCount.map { offset < $0 } ?? (page.items.count >= 40))
        } catch {
            if !Task.isCancelled { failure = "Could not load the library. Check the connection and try again." }
        }
    }
}
