import SwiftUI

/// Settings in the system layout: a large glyph on the left, capsule rows on the right.
struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var confirmSignOut = false

    var body: some View {
        @Bindable var state = appState
        HStack(alignment: .top, spacing: 80) {
            Image(systemName: "play.tv")
                .font(.system(size: 260, weight: .thin))
                .foregroundStyle(TVStyle.textTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            List {
                Section("Playback") {
                    Toggle("Play Next Episode Automatically", isOn: $state.playbackPreferences.autoPlayNext)
                    ChoiceRow("Intros and Credits", selection: $state.playbackPreferences.skipMode, options: [
                        (.auto, "Skip Automatically"), (.button, "Show Skip Button"), (.off, "Don't Skip"),
                    ])
                    if appState.playbackPreferences.autoPlayNext {
                        Toggle("Ask “Still Watching?”", isOn: $state.playbackPreferences.asksStillWatching)
                        if appState.playbackPreferences.asksStillWatching {
                            ChoiceRow("Ask After", selection: $state.playbackPreferences.stillWatchingEpisodes,
                                      options: [2, 3, 4, 5].map { ($0, "\($0) Episodes") })
                        }
                    }
                }
                Section {
                    ChoiceRow("Audio Language", selection: $state.playbackPreferences.audioLanguage,
                              options: languageOptions(appState.playbackPreferences.audioLanguage) + [("", "Original Language")])
                    ChoiceRow("Speakers", selection: $state.playbackPreferences.speakers, options: [
                        (.stereo, "Stereo"), (.surround, "Surround (5.1 or More)"),
                    ])
                    ChoiceRow("Subtitles", selection: $state.playbackPreferences.subtitleMode, options: [
                        (.forced, "Foreign Parts Only"), (.always, "Always"), (.off, "Off"),
                    ])
                    if appState.playbackPreferences.subtitleMode != .off {
                        ChoiceRow("Subtitle Language", selection: $state.playbackPreferences.subtitleLanguage,
                                  options: languageOptions(appState.playbackPreferences.subtitleLanguage))
                    }
                } header: {
                    Text("Audio and Subtitles")
                } footer: {
                    Text("Every title starts in these. A track you pick while watching becomes the new choice. Stereo mixes surround tracks down to two speakers with dialogue forward.")
                }
                Section("Account") {
                    LabeledContent("Server", value: appState.host)
                    LabeledContent("Signed In As", value: appState.session?.userName ?? "")
                    Button(role: .destructive) { confirmSignOut = true } label: {
                        // The system tint turns pale pink on the white focus platter; keep it a true red.
                        Text("Sign Out").foregroundStyle(Color(red: 0.86, green: 0.15, blue: 0.15))
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    if let days = BuildProfileInfo.daysRemaining {
                        LabeledContent("Signing Expires", value: days == 1 ? "In 1 day" : "In \(days) days")
                    }
                    NavigationLink("Diagnostics") { DiagnosticsView() }
                }
            }
            .frame(width: 800)
        }
        .padding(.horizontal, TVStyle.edge)
        .confirmationDialog("Sign out of \(appState.host)?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { appState.signOut() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The languages Settings lists, plus one picked in the player that isn't among them.
private func languageOptions(_ saved: String) -> [(String, String)] {
    let listed = PlaybackPreferences.languages.map { ($0.code, $0.name) }
    guard !saved.isEmpty, !listed.contains(where: { $0.0 == saved }) else { return listed }
    return listed + [(saved, PlaybackPreferences.name(for: saved))]
}

/// A setting with a few values: the row shows the current one and opens the list, as in Settings.
private struct ChoiceRow<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(Value, String)]

    init(_ title: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.title = title
        _selection = selection
        self.options = options
    }

    var body: some View {
        NavigationLink {
            ChoiceList(title: title, selection: $selection, options: options)
        } label: {
            LabeledContent(title, value: options.first { $0.0 == selection }?.1 ?? "")
        }
    }
}

private struct ChoiceList<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(Value, String)]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            ForEach(options, id: \.0) { value, label in
                Button {
                    selection = value
                    dismiss()
                } label: {
                    HStack {
                        Text(label)
                        Spacer()
                        if value == selection { Image(systemName: "checkmark") }
                    }
                }
            }
        }
        .frame(width: 800)
        .navigationTitle(title)
    }
}

/// The last requests to the server, newest first, for working out what went wrong.
struct DiagnosticsView: View {
    @Environment(AppState.self) private var appState
    @State private var entries: [APILogEntry] = []

    var body: some View {
        List(entries.reversed()) { entry in
            Button {} label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(entry.method) \(entry.path)")
                        .font(.callout)
                        .lineLimit(1)
                    Text([entry.status.map { "HTTP \($0)" } ?? "No response", "\(entry.durationMs) ms",
                          entry.timestamp.formatted(date: .omitted, time: .standard), entry.note]
                        .compactMap { $0 }.joined(separator: "  ·  "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task { entries = await appState.client?.apiLog ?? [] }
    }
}
