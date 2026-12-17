import Foundation

/// How playback carries on by itself, from Settings › Playback. The player reads a copy when it opens.
public struct PlaybackPreferences: Equatable, Sendable {
    enum SkipMode: String, CaseIterable, Sendable {
        /// Intros, recaps and credits skip by themselves, with a moment to undo.
        case auto
        /// A Skip button appears; nothing skips without a press.
        case button
        case off
    }

    /// What the TV's sound comes out of. Stereo downmixes 5.1 and 7.1 in the player, dialogue forward,
    /// and prefers a release's stereo track when it has one.
    enum Speakers: String, CaseIterable, Sendable { case stereo, surround }

    enum SubtitleMode: String, CaseIterable, Sendable {
        case off
        /// Only forced tracks: signs and foreign-language lines.
        case forced
        case always
    }

    /// ISO 639-2 ("eng"); empty plays each title's original language.
    var audioLanguage = "eng"
    var speakers = Speakers.stereo
    var subtitleMode = SubtitleMode.forced
    var subtitleLanguage = "eng"

    var autoPlayNext = true
    var skipMode = SkipMode.auto
    /// Pause and ask "Still Watching?" after this many episodes in a row started by themselves with no
    /// remote input (the kit counts).
    var asksStillWatching = true
    var stillWatchingEpisodes = 3

    /// The languages Settings offers, ISO 639-2 codes with their names.
    static let languages: [(code: String, name: String)] = [
        ("eng", "English"), ("spa", "Spanish"), ("fre", "French"), ("ger", "German"), ("ita", "Italian"),
        ("por", "Portuguese"), ("rus", "Russian"), ("ukr", "Ukrainian"), ("pol", "Polish"), ("jpn", "Japanese"),
        ("kor", "Korean"), ("chi", "Chinese"), ("hin", "Hindi"),
    ]

    /// The ISO 639-2 code to save for a track's language tag: the list's own code when it is one of
    /// them ("en" → "eng"), else Foundation's ("nl" → "nld"); nil when there is no usable tag.
    static func code(for tag: String?) -> String? {
        guard let tag = tag?.lowercased(), !tag.isEmpty, tag != "und" else { return nil }
        if let listed = languages.first(where: { language(tag, is: $0.code) }) { return listed.code }
        let three = tag.count == 3 ? tag : Locale.Language(identifier: tag).languageCode?.identifier(.alpha3)
        // Saved as the bibliographic code ("ell" → "gre"), as Remux and most files tag them.
        return three.map { code in bibliographic.first { $0.value == code }?.key ?? code }
    }

    /// ISO 639-2 bibliographic codes and their terminology twins ("gre" and "ell" are both Greek).
    static let bibliographic: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho", "cze": "ces", "dut": "nld",
        "fre": "fra", "geo": "kat", "ger": "deu", "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri",
        "may": "msa", "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
    ]

    /// The name Settings shows for a saved code ("nld" → "Dutch").
    static func name(for code: String) -> String {
        languages.first { $0.code == code }?.name
            ?? Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    /// "No English audio" for a release without the viewer's language; nil for "original language".
    func missingAudioNote(_ label: SourceLabel) -> String? {
        guard label.lacksAudio(in: audioLanguage) else { return nil }
        return "No \(Self.name(for: audioLanguage)) audio"
    }

    /// True when a track's language tag ("en", "eng", "English") is `code` (ISO 639-2, "eng").
    static func language(_ tag: String?, is code: String) -> Bool {
        guard let tag = tag?.lowercased(), !tag.isEmpty, !code.isEmpty else { return false }
        if tag == code { return true }
        // Bibliographic and terminology codes, and two-letter tags, through Foundation's table.
        let wanted = bibliographic[code] ?? code
        let normalized = bibliographic[tag] ?? Locale.Language(identifier: tag).languageCode?.identifier(.alpha3) ?? tag
        if normalized == wanted { return true }
        let name = languages.first { $0.code == code }?.name.lowercased()
        return tag == name
    }

    private static let keys = (autoPlay: "pref.autoPlayNext", skip: "pref.skipMode",
                               ask: "pref.asksStillWatching", episodes: "pref.stillWatchingEpisodes")
    private static let trackKeys = (audio: "pref.audioLanguage", speakers: "pref.speakers",
                                    subtitles: "pref.subtitleMode", subtitleLanguage: "pref.subtitleLanguage")

    static func load(_ defaults: UserDefaults = .standard) -> PlaybackPreferences {
        var prefs = PlaybackPreferences()
        if let value = defaults.object(forKey: keys.autoPlay) as? Bool { prefs.autoPlayNext = value }
        if let raw = defaults.string(forKey: keys.skip), let mode = SkipMode(rawValue: raw) { prefs.skipMode = mode }
        if let value = defaults.object(forKey: keys.ask) as? Bool { prefs.asksStillWatching = value }
        if let value = defaults.object(forKey: keys.episodes) as? Int, value > 0 { prefs.stillWatchingEpisodes = value }
        // Codes saved before they were kept bibliographic ("nld" → "dut") are read as such.
        if let value = defaults.string(forKey: trackKeys.audio) { prefs.audioLanguage = value.isEmpty ? "" : code(for: value) ?? value }
        if let raw = defaults.string(forKey: trackKeys.speakers), let value = Speakers(rawValue: raw) { prefs.speakers = value }
        if let raw = defaults.string(forKey: trackKeys.subtitles), let value = SubtitleMode(rawValue: raw) { prefs.subtitleMode = value }
        if let value = defaults.string(forKey: trackKeys.subtitleLanguage), !value.isEmpty {
            prefs.subtitleLanguage = code(for: value) ?? value
        }
        return prefs
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(autoPlayNext, forKey: Self.keys.autoPlay)
        defaults.set(skipMode.rawValue, forKey: Self.keys.skip)
        defaults.set(asksStillWatching, forKey: Self.keys.ask)
        defaults.set(stillWatchingEpisodes, forKey: Self.keys.episodes)
        defaults.set(audioLanguage, forKey: Self.trackKeys.audio)
        defaults.set(speakers.rawValue, forKey: Self.trackKeys.speakers)
        defaults.set(subtitleMode.rawValue, forKey: Self.trackKeys.subtitles)
        defaults.set(subtitleLanguage, forKey: Self.trackKeys.subtitleLanguage)
    }
}
