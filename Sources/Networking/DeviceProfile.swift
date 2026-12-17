import Foundation

/// What this app plays, as Jellyfin's DeviceProfile. libmpv demuxes and decodes nearly everything, so
/// every common container and codec is declared for direct play and the server never transcodes or
/// remuxes. Keep it stable: Remux saves it per device and ranks the item-page prewarm with it, so a
/// different profile at Play could pick a different release than the one already warmed.
enum DeviceProfile {
    static var libmpv: [String: Any] { [
        "Name": "JellyTV libmpv",
        "MaxStreamingBitrate": 200_000_000,
        "MaxStaticBitrate": 200_000_000,
        "DirectPlayProfiles": [
            [
                "Type": "Video",
                "Container": "mkv,mp4,m4v,mov,webm,ts,avi,mpeg,wmv",
                "VideoCodec": "h264,hevc,av1,vp9,vp8,mpeg2video,mpeg4,vc1",
                "AudioCodec": "aac,ac3,eac3,truehd,dts,flac,opus,mp3,vorbis,alac,pcm_s16le,pcm_s24le,mp2",
            ],
        ],
        // Only reached when a source can't be played as it is. Copy streams into HLS where possible.
        "TranscodingProfiles": [
            [
                "Type": "Video",
                "Container": "mp4",
                "Protocol": "hls",
                "VideoCodec": "hevc,h264",
                "AudioCodec": "aac,ac3,eac3,flac,opus",
            ],
        ],
        "ContainerProfiles": [[String: Any]](),
        "CodecProfiles": [[String: Any]](),
        // libmpv renders every embedded format itself, ASS styling included.
        "SubtitleProfiles": [
            "srt", "subrip", "ass", "ssa", "vtt", "webvtt", "pgs", "pgssub", "dvdsub", "dvbsub", "mov_text", "ttml",
        ].map { ["Format": $0, "Method": "Embed"] } + [
            "srt", "subrip", "ass", "ssa", "vtt", "webvtt",
        ].map { ["Format": $0, "Method": "External"] },
    ] }
}
