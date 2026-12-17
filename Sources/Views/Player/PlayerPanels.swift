import SwiftUI

// JellyTV's own panels in the shared player (TVPlayerKit): the release list and the Episodes row. The
// kit draws Settings (audio and subtitles) and Playback Speed. Back closes a panel and focus returns to the button that opened it.

/// Every release Remux listed, Automatic first, each saying where it comes from and what it is.
struct SourcesPanel: View {
    let model: PlayerUIModel
    let controller: PlaybackController
    @FocusState private var focus: String?

    private static let autoID = "auto"

    /// The releases below Automatic. The auto answer's first source carries the item's own id: it is
    /// the automatic pick itself, described on the Automatic row.
    private var releases: [MediaSource] {
        controller.sources.filter { $0.id != controller.current.id }
    }

    private var autoPick: MediaSource? {
        controller.sources.first { $0.id == controller.current.id }
            ?? (controller.requestedSourceId == nil ? controller.playing : nil)
    }

    private var currentID: String {
        guard let requested = controller.requestedSourceId else { return Self.autoID }
        return controller.playing?.id ?? requested
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Sources")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white)
                Text(summary)
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(spacing: 12) {
                        Button {
                            select(nil, isCurrent: currentID == Self.autoID)
                        } label: {
                            SourceRowLabel(
                                title: "Automatic",
                                subtitle: autoPick.map { "Now: " + SourceLabel($0).title } ?? "Use the server’s preferred source",
                                meta: "Falls back to another release if one won't start",
                                seeders: nil,
                                symbol: "sparkles",
                                isCurrent: currentID == Self.autoID,
                                note: nil
                            )
                        }
                        .remoteButtonStyle(TVRowButtonStyle(multiline: true))
                        .focused($focus, equals: Self.autoID)
                        .id(Self.autoID)
                        .accessibilityIdentifier("player.source.auto")

                        ForEach(releases, id: \.id) { source in
                            let label = SourceLabel(source)
                            Button {
                                select(source.id, isCurrent: currentID == source.id)
                            } label: {
                                SourceRowLabel(
                                    title: label.title.isEmpty ? (source.name ?? "Release") : label.title,
                                    subtitle: label.filename,
                                    meta: meta(label),
                                    seeders: label.kind == .torrent ? label.seeders : nil,
                                    symbol: label.kindSymbol,
                                    isCurrent: currentID == source.id,
                                    note: controller.preferences.missingAudioNote(label)
                                        ?? (isAutoPick(source) ? "Automatic's pick" : (label.probed ? nil : "Not checked yet"))
                                )
                            }
                            .remoteButtonStyle(TVRowButtonStyle(multiline: true))
                            .focused($focus, equals: source.id)
                            .id(source.id)
                        }

                        if controller.isLoadingSources {
                            HStack(spacing: 16) {
                                ProgressView().tint(.white).scaleEffect(0.8)
                                Text("Loading releases…")
                                    .font(.system(size: 25, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                            .frame(maxWidth: .infinity, minHeight: 90)
                        }
                    }
                    // Room inside the clip for the focused row's lift (12 pt each side, 4 pt above and below).
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.never)
                // Clipped, as the kit's Settings columns: a long list scrolls inside the glass
                // instead of drawing over the heading and past the panel.
                .frame(maxHeight: 520)
                .padding(.horizontal, -14)
                .onAppear {
                    // The current release may be far down a lazy list: bring it on screen, then focus it.
                    let target = currentID
                    proxy.scrollTo(target, anchor: .center)
                    focus = target
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        if focus != target { focus = target }
                    }
                }
            }
        }
        .padding(36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .padding(.horizontal, TVStyle.edge)
        .padding(.bottom, 58)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("player.sourcesPanel")
        .defaultFocus($focus, currentID, priority: .userInitiated)
    }

    /// A release (nil: Automatic). The one playing just closes the panel.
    private func select(_ sourceId: String?, isCurrent: Bool) {
        model.finishPanelChoice()
        if !isCurrent { controller.switchSource(to: sourceId) }
    }

    /// The same release Automatic is playing, listed again under its own id.
    private func isAutoPick(_ source: MediaSource) -> Bool {
        guard let autoPick, autoPick.id != source.id else { return false }
        if let hash = PlaybackRules.infoHash(autoPick), hash == PlaybackRules.infoHash(source) { return true }
        guard let file = autoPick.remux?.providerInfo?.filename else { return false }
        return file == source.remux?.providerInfo?.filename
    }

    private var summary: String {
        let count = releases.count
        var parts = [JellyPlayerSession.titles(controller.current, detail: nil).subtitle ?? controller.current.title]
        if count > 0 { parts.append(count == 1 ? "1 other release" : "\(count) other releases") }
        return parts.joined(separator: "  ·  ")
    }

    /// "21.8 GB · Torrent · EAC3 5.1 English" (seeders are drawn separately, with their dot).
    private func meta(_ label: SourceLabel) -> String {
        var parts: [String] = []
        if let size = label.sizeBytes, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        switch label.kind {
        case .torrent: parts.append("Torrent")
        case .web: parts.append(label.host.map { "Web · \($0)" } ?? "Web link")
        case .debrid(let cached): parts.append(cached ? "Cached on debrid" : "Debrid")
        case .unknown: break
        }
        if let audio = label.audio { parts.append(audio) }
        return parts.joined(separator: "  ·  ")
    }
}

/// Line 1: "Torrentio · 4K · HEVC · Dolby Vision". Line 2: the file name. Line 3: seeders with a
/// health dot, size, kind and audio. A checkmark marks the release playing (never colour alone).
private struct SourceRowLabel: View {
    let title: String
    let subtitle: String?
    let meta: String
    let seeders: Int?
    let symbol: String
    let isCurrent: Bool
    let note: String?
    @Environment(\.tvRowIsFocused) private var isFocused

    private var primary: Color { isFocused ? .black : .white }
    private var secondary: Color { isFocused ? .black.opacity(0.66) : .white.opacity(0.64) }

    private var seedColor: Color {
        guard let seeders else { return secondary }
        if seeders >= 25 { return isFocused ? Color(red: 0.08, green: 0.48, blue: 0.22) : Color(red: 0.32, green: 0.88, blue: 0.48) }
        return isFocused ? Color(red: 0.62, green: 0.38, blue: 0.0) : Color(red: 0.98, green: 0.78, blue: 0.28)
    }

    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(secondary)
                .frame(width: 36)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 27, weight: .semibold))
                    .foregroundStyle(primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 23, weight: .regular))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 10) {
                    if let seeders {
                        Circle().fill(seedColor).frame(width: 10, height: 10)
                        Text(seeders == 1 ? "1 seeder" : "\(seeders) seeders")
                        if !meta.isEmpty { Text("·") }
                    }
                    Text(meta)
                }
                .font(.system(size: 23, weight: .medium).monospacedDigit())
                .foregroundStyle(secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 16)

            if let note {
                Text(note)
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(secondary)
            }
            if isCurrent {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark").font(.system(size: 21, weight: .bold))
                    Text("Playing")
                }
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(isFocused ? .white : .black)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(isFocused ? Color.black : Color.white))
            }
        }
        .padding(.vertical, 14)
    }
}

/// Down in the player (or the Episodes button): the show's episodes as a row of stills, opened on the
/// one playing. Select plays another from where it was left, in the same player; Up or Back closes the
/// row.
struct EpisodesPanel: View {
    let model: PlayerUIModel
    let controller: PlaybackController

    private static let thumb = CGSize(width: 336, height: 189)
    /// Top inset + artwork + caption + room for the focused card's caption to step down.
    private static let rowHeight: CGFloat = 28 + thumb.height + 14 + 62 + 34

    var body: some View {
        let current = controller.current.id
        PlayerEpisodesRow(
            model: model,
            heading: controller.current.seriesName ?? "Episodes",
            items: controller.episodeRun,
            currentID: current,
            height: Self.rowHeight,
            // Not aired yet: nothing to play, and the row stays open.
            isSelectable: { !$0.isUnreleased },
            onSelect: { episode in
                // The one playing just closes the row.
                if episode.id != current { controller.play(episode: episode) }
            }
        ) { episode in
            EpisodeCardLabel(
                imageURL: controller.client.thumbURL(episode),
                title: title(episode),
                subtitle: episode.id == current ? "Now playing" : subtitle(episode),
                progress: episode.id == current ? nil : episode.progress,
                isWatched: episode.id != current && episode.isPlayed,
                badge: episode.id == current ? "Now Playing" : nil,
                size: Self.thumb
            )
            .opacity(episode.isUnreleased ? 0.5 : 1)
        }
    }

    /// "S2, E4 · Title" when the row spans seasons, else "4. Title".
    private func title(_ episode: BaseItem) -> String {
        let seasons = Set(controller.episodeRun.compactMap(\.parentIndexNumber))
        if seasons.count > 1, let label = episode.episodeLabel { return "\(label) · \(episode.title)" }
        return [episode.indexNumber.map { "\($0)." }, episode.title].compactMap { $0 }.joined(separator: " ")
    }

    private func subtitle(_ episode: BaseItem) -> String? {
        if let coming = episode.comingLabel { return coming }
        if let progress = episode.progress, episode.runtimeSeconds > 0 {
            return "\(max(1, Int(((1 - progress) * episode.runtimeSeconds / 60).rounded(.up)))) min left"
        }
        return episode.runtimeSeconds > 0 ? ItemFacts.duration(episode.runtimeSeconds) : nil
    }
}
