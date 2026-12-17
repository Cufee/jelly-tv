import SwiftUI

// MARK: - Tokens

/// JellyTV's own colours: a near-black canvas, white type, and artwork as the only colour. Card sizes,
/// spacing and type the three apps share come from the kit's `TVStyle`.
enum Theme {
    static let canvas = Color(red: 0.027, green: 0.029, blue: 0.039)
    static let surfaceStrong = Color.white.opacity(0.13)
    static let progressTrack = Color.white.opacity(0.30)

    /// The single accent: watched progress. The app is monochrome by design; artwork is the colour.
    static let accent = Color.white
}

/// Decode sizes in pixels. Apple TV 4K renders the UI at 2×, and focus scales cards up ~10%.
enum ArtworkSize {
    static let poster: CGFloat = 600
    static let thumbnail: CGFloat = 1000
    static let backdrop: CGFloat = 1920
}

// MARK: - Artwork

/// Remote artwork with a quiet tinted placeholder so missing or slow images never look broken.
struct Artwork: View {
    let url: String?
    var maxPixelSize: CGFloat = ArtworkSize.poster
    var tintHex: String? = nil
    var placeholderSymbol: String? = nil

    var body: some View {
        // The image sits in an overlay so an aspect-fill picture can never widen its container;
        // the frame the caller sets is the frame the artwork gets.
        Color.clear
            .overlay {
                CachedArtworkView(urlString: url, maxPixelSize: maxPixelSize, contentMode: .fill) {
                    ArtworkPlaceholder(tintHex: tintHex, symbol: placeholderSymbol)
                }
            }
            .clipped()
    }
}

struct ArtworkPlaceholder: View {
    var tintHex: String? = nil
    var symbol: String? = nil

    var body: some View {
        let tint = Color(hex: tintHex) ?? Color(red: 0.30, green: 0.34, blue: 0.46)
        ZStack {
            Color(red: 0.075, green: 0.08, blue: 0.10)
            LinearGradient(
                colors: [tint.opacity(0.42), tint.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(.white.opacity(0.22))
            }
        }
    }
}

/// Thin progress bar drawn inside the bottom edge of a thumbnail.
struct ProgressStrip: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(Theme.progressTrack)
            .frame(height: 5)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Theme.accent)
                    .scaleEffect(x: min(1, max(0.02, fraction)), y: 1, anchor: .leading)
            }
            .clipShape(Capsule())
    }
}

// MARK: - Cards

/// 2:3 poster with a two-line title. Use as the label of a `.borderless` button: only the artwork lifts on
/// focus and the text moves out of its way, the standard tvOS lockup.
struct PosterCardLabel: View {
    let imageURL: String?
    let title: String
    var subtitle: String? = nil
    /// Short note drawn on the artwork, such as "3 unwatched".
    var badge: String? = nil
    var progress: Double? = nil
    var isWatched = false

    var body: some View {
        // Always as tall as two title lines and a subtitle, with the subtitle right under the title.
        // A row takes its height from its first card, so a short first caption would otherwise cut
        // every longer title after it down to one line.
        TVCardLabel(size: TVStyle.posterSize, cornerRadius: TVStyle.cardRadius, captionHeight: TVStyle.cardTitleHeight + 34) {
            Artwork(
                url: imageURL,
                maxPixelSize: ArtworkSize.poster,
                placeholderSymbol: "film"
            )
            .overlay(alignment: .bottomLeading) {
                if let badge {
                    ArtworkBadge(text: badge)
                        .padding(10)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isWatched { WatchedMark() }
            }
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 { ProgressOverlay(fraction: progress) }
            }
        } caption: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(TVStyle.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle {
                    Text(subtitle)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// A progress strip over a darkened bottom edge, for started items.
struct ProgressOverlay: View {
    let fraction: Double

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
                .frame(height: 64)
            ProgressStrip(fraction: fraction)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
        }
    }
}

/// The watched check in an artwork's top corner.
struct WatchedMark: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 28, weight: .semibold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .black.opacity(0.55))
            .padding(12)
    }
}

/// Small dark capsule drawn over artwork.
struct ArtworkBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 23, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.68), in: Capsule())
    }
}

/// 16:9 episode thumbnail with optional progress, a watched mark, and two text lines.
struct EpisodeCardLabel: View {
    let imageURL: String?
    var tintHex: String? = nil
    let title: String
    var subtitle: String? = nil
    var detail: String? = nil
    var progress: Double? = nil
    var isWatched = false
    var badge: String? = nil
    var size: CGSize = TVStyle.thumbSize

    var body: some View {
        TVCardLabel(size: size, cornerRadius: TVStyle.cardRadius) {
            Artwork(
                url: imageURL,
                maxPixelSize: ArtworkSize.thumbnail,
                tintHex: tintHex,
                placeholderSymbol: "play.rectangle"
            )
            .overlay(alignment: .bottom) {
                if let progress, progress > 0 { ProgressOverlay(fraction: progress) }
            }
            .overlay(alignment: .topTrailing) {
                if isWatched { WatchedMark() }
            }
            .overlay(alignment: .topLeading) {
                if let badge {
                    ArtworkBadge(text: badge)
                        .padding(12)
                }
            }
        } caption: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(TVStyle.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(1)
                }
                if let detail {
                    Text(detail)
                        .font(TVStyle.cardSubtitle)
                        .foregroundStyle(TVStyle.textTertiary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
            }
        }
    }
}

/// Grey poster blocks laid out like a `TVFocusGrid` of `PosterCardLabel`s, shown while the grid loads.
/// A grid has no title line, so `TVShelfSkeleton`'s blocks would sit a header lower than its posters.
struct PosterGridSkeleton: View {
    var rows = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 60) {
            ForEach(0..<rows, id: \.self) { _ in
                HStack(spacing: TVStyle.cardGap) {
                    ForEach(0..<6, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: TVStyle.cardRadius, style: .continuous)
                            .fill(TVStyle.surface)
                            .frame(width: TVStyle.posterSize.width, height: TVStyle.posterSize.height)
                            // The caption gap and two-line title under each poster.
                            .padding(.bottom, 28 + TVStyle.cardTitleHeight + 34)
                    }
                }
            }
        }
        .padding(.horizontal, TVStyle.edge)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Buttons

/// Pill buttons for hero and detail actions: the kit's tvOS 27 capsule. Only the focused pill is solid
/// white; the primary action is a slightly brighter glass pill at rest.
extension ButtonStyle where Self == TVPillButtonStyle {
    static var pillPrimary: TVPillButtonStyle { TVPillButtonStyle(isPrimary: true) }
    static var pill: TVPillButtonStyle { TVPillButtonStyle() }
}

// MARK: - Text helpers

/// Small metadata line such as "TV · 2023 · Adventure, Drama".
struct MetadataLine: View {
    let parts: [String]
    var font: Font = .system(size: 25, weight: .medium)
    var color: Color = TVStyle.textSecondary

    var body: some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: "  ·  "))
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

enum Format {
    static func timecode(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func rate(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(String(format: "%g", rate))×"
    }
}

extension Color {
    init?(hex: String?) {
        guard let hex else { return nil }
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard clean.count == 6, let value = UInt64(clean, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}
