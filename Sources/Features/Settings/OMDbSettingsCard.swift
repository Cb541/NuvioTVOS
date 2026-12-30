import SwiftUI

struct OMDbSettingsCard: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.nuvioColors) private var colors
    @State private var checking = false
    @State private var status: String?

    var body: some View {
        @Bindable var omdb = settings.omdb
        VStack(alignment: .leading, spacing: NuvioTheme.spacing.md) {
            SettingsCard(title: "OMDb", footnote: L10n.text("settings.omdb.footnote", fallback: "Use your own API key from omdbapi.com. The key stays in this profile's Keychain.")) {
                SettingsToggle(title: L10n.text("settings.omdb.enable", fallback: "Enable OMDb"), isOn: $omdb.enabled)
                SecureField("OMDb API key", text: $omdb.apiKey)
                    .nuvioText(NuvioTextStyles.bodyCompact)
                    .padding(NuvioTheme.spacing.md)
                    .background(colors.field, in: RoundedRectangle(cornerRadius: NuvioTheme.shapes.field))
                    .accessibilityLabel("OMDb API key")
                SettingsToggle(title: L10n.text("settings.omdb.title_ratings", fallback: "IMDb title ratings"), isOn: $omdb.titleRatings)
                SettingsToggle(title: L10n.text("settings.omdb.episode_ratings", fallback: "Individual episode ratings"), isOn: $omdb.episodeRatings)
                SettingsRow(
                    title: checking ? "Checking…" : "Test API key",
                    subtitle: status,
                    action: {
                        guard !checking, !omdb.apiKey.isEmpty else { return }
                        let key = omdb.apiKey
                        checking = true
                        Task { @MainActor in
                            let rating = await OMDbClient.shared.titleRating(imdbId: "tt0111161", apiKey: key)
                            status = rating == nil ? "Unable to verify. Check the key and internet connection." : "OMDb connected."
                            checking = false
                        }
                    }
                )
                .disabled(checking || omdb.apiKey.isEmpty)
            }
        }
    }
}
