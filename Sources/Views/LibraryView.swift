import SwiftUI

/// The Movies or Shows tab: the whole library as a poster grid, six across on the HIG grid, with a
/// row of sort choices above it.
struct LibraryView: View {
    enum Kind { case movies, shows }

    enum Sort: String, CaseIterable, Hashable {
        case server, titleOrder, rating, newest

        var title: String {
            switch self {
            case .server: "Default"
            case .titleOrder: "Title"
            case .rating: "Top Rated"
            case .newest: "Newest"
            }
        }

        var sortBy: String? {
            switch self {
            case .server: nil
            case .titleOrder: "SortName"
            case .rating: "CommunityRating"
            case .newest: "PremiereDate"
            }
        }

        var sortOrder: String? {
            switch self {
            case .server: nil
            case .titleOrder: "Ascending"
            case .rating, .newest: "Descending"
            }
        }
    }

    @Environment(AppState.self) private var appState
    let kind: Kind
    @State private var sort: Sort = .server
    @State private var items: [BaseItem] = []
    @State private var total = 0
    @State private var phase: Phase = .loading
    @State private var isLoadingMore = false

    enum Phase: Equatable { case loading, loaded, failed(String) }

    private var title: String { kind == .movies ? "Movies" : "Shows" }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 30) {
                Picker("Sort", selection: $sort) {
                    ForEach(Sort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 900)
                .padding(.horizontal, TVStyle.edge)
                // Full width, so Down from any tab lands on the sort picker first, not on a poster
                // under the tab.
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()

                switch phase {
                case .loading:
                    // Only the top row takes focus: focusing the whole two-row block would scroll the page.
                    PosterGridSkeleton()
                        .overlay(alignment: .top) {
                            Color.clear.frame(height: TVStyle.posterSize.height).focusable()
                        }
                case .failed(let message):
                    TVStateMessage(
                        symbol: "wifi.exclamationmark", title: "Can't Load \(title)", message: message,
                        actionTitle: "Try Again", action: { Task { await load(reset: true) } }
                    )
                    .frame(height: 600)
                case .loaded where items.isEmpty:
                    TVStateMessage(symbol: kind == .movies ? "film" : "tv", title: "No \(title)",
                                 message: "This library is empty.")
                        .frame(height: 600)
                        .focusable()
                case .loaded:
                    TVFocusGrid(items, columns: 6, columnSpacing: TVStyle.cardGap, rowSpacing: 60, entersAtFirst: true) { item in
                        ItemCard(item: item)
                            .onAppear {
                                if item.id == items.last?.id { Task { await load(reset: false) } }
                            }
                    }
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 80)
        }
        .scrollClipDisabled()
        .ignoresSafeArea(edges: .horizontal)
        .background(Theme.canvas.ignoresSafeArea())
        .task(id: sort) { await load(reset: true) }
    }

    private func load(reset: Bool) async {
        guard let client = appState.client else { return }
        if reset {
            phase = items.isEmpty ? .loading : phase
        } else {
            guard !isLoadingMore, items.count < total else { return }
            isLoadingMore = true
        }
        defer { isLoadingMore = false }
        do {
            let page = try await client.items(
                types: [kind == .movies ? .movie : .series],
                sortBy: sort.sortBy, sortOrder: sort.sortOrder, start: reset ? 0 : items.count, limit: 60
            )
            items = reset ? page.items : items + page.items
            total = page.totalRecordCount ?? items.count
            phase = .loaded
        } catch JellyfinError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            if reset || items.isEmpty { phase = .failed(JellyfinError.viewerMessage(for: error, host: client.host)) }
        }
    }
}
