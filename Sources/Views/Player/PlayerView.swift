import SwiftUI

/// TVPlayerKit's `PlayerScreen` with JellyTV's Sources list and Episodes row.
struct PlayerView: View {
    let controller: PlaybackController
    @Environment(AppState.self) private var appState
    @State private var session: JellyPlayerSession?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session {
                PlayerScreen(session: session) { panel, model in
                    switch panel {
                    case .episodes:
                        EpisodesPanel(model: model, controller: controller)
                    case .sources:
                        SourcesPanel(model: model, controller: controller)
                    case .options, .custom:
                        EmptyView()
                    }
                } overlay: { model in
                    PlayerReporting(model: model, controller: controller)
                }
                .environment(\.tvArtwork, Self.artwork)
                .environment(\.tvAccent, Theme.accent)
            }
        }
        .onAppear {
            if session == nil { session = JellyPlayerSession(controller: controller, appState: appState) }
        }
    }

    /// The player's stills and backdrops through JellyTV's downsampling image cache.
    private static let artwork = TVArtworkProvider(id: "jellytv") { request in
        AnyView(Artwork(
            url: request.artwork.url,
            maxPixelSize: request.maxPixelSize,
            tintHex: request.artwork.tintHex,
            placeholderSymbol: request.placeholderSymbol
        ))
    }
}

/// Tells the controller what the player shows: a pause or play is reported to the server at once, and
/// Remux's live figures are fetched only while the bar is up. A new release drops the last one's undo.
private struct PlayerReporting: View {
    let model: PlayerUIModel
    let controller: PlaybackController

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .onChange(of: model.engine.isPaused) { _, _ in
                if controller.phase == .playing { controller.notePlaybackStateChanged() }
            }
            .onChange(of: model.showsHUD, initial: true) { _, visible in controller.hudVisible = visible }
            // The last release's Watch Intro would seek this one to a time that may not fit.
            .onChange(of: controller.playing?.id) { _, _ in model.sourceChanged() }
    }
}
