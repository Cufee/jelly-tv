import SwiftUI

struct RootView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            switch appState.phase {
            case .launching:
                ProgressView()
            case .signedOut:
                SignInView()
                    .transition(.opacity)
            case .signedIn:
                MainTabView()
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: appState.phase)
        // The player handles Back itself (one layer per press); the cover only closes when it says so.
        .fullScreenCover(item: Binding(
            get: { appState.playback },
            set: { if $0 == nil { appState.closePlayer() } }
        )) { controller in
            PlayerView(controller: controller)
                .environment(appState)
        }
    }
}
