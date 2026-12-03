import SwiftUI

/// Longer explanations of how the app works, opened from Settings.
struct SettingsHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    section("Recording") {
                        row("video.fill", "Saved as you go",
                            "Video is recorded in short clips, and each one uploads to your Google Drive as soon as it's done.")
                        row("arrow.clockwise", "Uploads retry on their own",
                            "If an upload fails, Just Capture keeps trying. If it still can't get through, tap Retry in My Clips.")
                        row("location.fill", "Your location",
                            "With Save location on, where you are is saved with each recording, on your phone and in your Drive.")
                        row("exclamationmark.triangle.fill", "Keep the app open",
                            "Leaving the app or locking your phone stops recording. A phone call can too, so check afterward.",
                            tint: Theme.warning)
                    }
                    section("Notifying People") {
                        row("envelope.fill", "An email when you start",
                            "The people you add get an email from your Gmail with a link to your recording, your message, and your location if it's on.")
                        row("exclamationmark.icloud.fill", "If your Drive fills up",
                            "They're told, and the rest of your clips upload once there's space again.")
                    }
                    section("Storage") {
                        row("iphone", "Clips stay on your phone",
                            "Delete old recordings in My Clips to free up space.")
                        row("checkmark.icloud.fill", "Your Drive copy stays",
                            "Deleting a clip from My Clips doesn't delete its folder on Google Drive.")
                    }

                    Link(destination: AppConfig.homepageURL) {
                        Label("More details on the website", systemImage: "arrow.up.right.square")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.top, 16)
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("How It Works")
            .toolbar {
                // A chevron rather than "Done": nothing here is being
                // confirmed, the sheet just slides back down.
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .tint(Theme.accent)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .padding(.leading, 16)
            VStack(alignment: .leading, spacing: 16, content: content)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius))
        }
        .padding(.top, 8)
    }

    private func row(_ systemImage: String, _ title: String, _ text: String, tint: Color = Theme.accent) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    SettingsHelpView()
}
