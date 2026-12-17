import SwiftUI

/// The system tab bar at the top: Home, Movies, Shows, Settings, and Search at the trailing end as the
/// HIG places it. Back from a page's content returns focus to the bar; Back on the
/// bar leaves the app, the platform's rule.
struct MainTabView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var state = appState
        TabView(selection: $state.selectedTab) {
            Tab("Home", systemImage: "house", value: AppState.AppTab.home) {
                ItemStack(tab: .home) { HomeView() }
            }
            Tab("Movies", systemImage: "film", value: AppState.AppTab.movies) {
                ItemStack(tab: .movies) { LibraryView(kind: .movies) }
            }
            Tab("Shows", systemImage: "tv", value: AppState.AppTab.shows) {
                ItemStack(tab: .shows) { LibraryView(kind: .shows) }
            }
            Tab("Settings", systemImage: "gearshape", value: AppState.AppTab.settings) {
                NavigationStack { SettingsView() }
            }
            Tab(value: AppState.AppTab.search, role: .search) {
                ItemStack(tab: .search) { SearchView() }
            }
        }
    }
}

/// A tab's navigation stack. Every page it opens is an entry of one list, in the order opened, so
/// Back always returns through them in reverse.
///
/// Do not open a page with `navigationDestination(item:)` or `(isPresented:)`: SwiftUI keeps such a
/// page in front of every page pushed after it.
struct ItemStack<Root: View>: View {
    @Environment(AppState.self) private var appState
    let tab: AppState.AppTab
    @ViewBuilder var root: () -> Root
    @State private var path: [BaseItem] = []

    var body: some View {
        NavigationStack(path: $path) {
            root()
                .navigationDestination(for: BaseItem.self) { item in
                    ItemDetailView(item: item)
                }
        }
        .environment(\.openItem, OpenItemAction { path.append($0) })
        // A page asked for without a press: the title of a player tvOS ended (or one left for hours),
        // or `--ui-detail <id>` in a walkthrough. The tab on screen opens it, unless it already shows it.
        .task { await openRequestedPage() }
        .onChange(of: appState.launchDetailId) { Task { await openRequestedPage() } }
    }

    private func openRequestedPage() async {
        guard appState.selectedTab == tab, let id = appState.launchDetailId, let client = appState.client else { return }
        appState.launchDetailId = nil
        guard path.last?.id != id, let item = try? await client.item(id),
              appState.selectedTab == tab, path.last?.id != id else { return }
        path.append(item)
    }
}

struct OpenItemAction {
    var open: (BaseItem) -> Void = { _ in }
    func callAsFunction(_ item: BaseItem) { open(item) }
}

extension EnvironmentValues {
    @Entry var openItem = OpenItemAction()
}
