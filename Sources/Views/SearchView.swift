import SwiftUI

/// The system search keyboard above live results: movies and shows that match, as posters.
struct SearchView: View {
    @Environment(AppState.self) private var appState
    @State private var query = ""
    @State private var results: [BaseItem] = []
    @State private var phase: Phase = .idle

    enum Phase: Equatable { case idle, searching, loaded, failed(String) }

    var body: some View {
        ScrollView(.vertical) {
            Group {
                switch phase {
                case .idle:
                    EmptyView()
                case .searching where results.isEmpty:
                    PosterGridSkeleton()
                case .failed(let message):
                    TVStateMessage(symbol: "wifi.exclamationmark", title: "Can't Search", message: message,
                                 actionTitle: "Try Again", action: { Task { await search(query) } })
                        .frame(height: 500)
                case .loaded where results.isEmpty:
                    TVStateMessage(symbol: "magnifyingglass", title: "No Results",
                                 message: "Nothing matches “\(query)”. Check the spelling or try another title.")
                        .frame(height: 500)
                default:
                    TVFocusGrid(results, columns: 6, columnSpacing: TVStyle.cardGap, rowSpacing: 60) { item in
                        ItemCard(item: item)
                    }
                }
            }
            .padding(.top, 30)
            .padding(.bottom, 80)
        }
        .scrollClipDisabled()
        .ignoresSafeArea(edges: .horizontal)
        .searchable(text: $query, prompt: Text("Movies and Shows"))
        .task(id: query) {
            // Wait for a pause in typing before asking the server.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await search(query)
        }
    }

    private func search(_ term: String) async {
        let term = term.trimmingCharacters(in: .whitespaces)
        guard let client = appState.client, term.count >= 2 else {
            results = []
            phase = .idle
            return
        }
        phase = .searching
        do {
            let found = try await client.search(term)
            guard term == query.trimmingCharacters(in: .whitespaces) else { return }
            results = found
            phase = .loaded
        } catch is CancellationError {
        } catch {
            phase = .failed(JellyfinError.viewerMessage(for: error, host: client.host))
        }
    }
}
