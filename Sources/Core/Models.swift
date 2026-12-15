import Foundation

enum Source: String, Codable, CaseIterable, Identifiable, Sendable {
    case local, yandex, vk, soundcloud, spotify, youtube
    var referenceOnly: Bool { self == .spotify || self == .youtube }
    var id: String { rawValue }
    var name: String {
        switch self {
        case .local: "На iPhone"
        case .yandex: "Яндекс Музыка"
        case .vk: "VK Музыка"
        case .soundcloud: "SoundCloud"
        case .spotify: "Spotify"
        case .youtube: "YouTube"
        }
    }
    var symbol: String {
        switch self {
        case .local: "folder.fill"
        case .yandex: "sparkle"
        case .vk: "music.note"
        case .soundcloud: "cloud.fill"
        case .spotify: "music.note.list"
        case .youtube: "play.rectangle.fill"
        }
    }
}

struct Track: Codable, Hashable, Identifiable, Sendable {
    let source: Source
    let key: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var artwork: URL?
    var permalink: URL?
    var localFile: String?
    var localCover: String?
    var isrc: String?
    var bpm: Double?
    var instrumental: Bool?
    var languageCode: String?
    var id: String { source.rawValue + ":" + key }
    var recording: String { artist.folded + "|" + title.folded }
    var signatures: Set<String> {
        var result: Set<String> = [id, recording]
        if let isrc, !isrc.isEmpty { result.insert("isrc:" + isrc.uppercased()) }
        return result
    }

    init(source: Source, key: String, title: String, artist: String, album: String = "",
         duration: Double = 0, artwork: URL? = nil, permalink: URL? = nil, localFile: String? = nil,
         localCover: String? = nil, isrc: String? = nil, bpm: Double? = nil,
         instrumental: Bool? = nil, languageCode: String? = nil) {
        self.source = source
        self.key = key
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration.isFinite ? max(0, duration) : 0
        self.artwork = artwork
        self.permalink = permalink
        self.localFile = localFile
        self.localCover = localCover
        self.isrc = isrc
        self.bpm = bpm
        self.instrumental = instrumental
        self.languageCode = languageCode
    }
}

struct RemoteList: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
}

struct Stream: Sendable {
    let url: URL
    let quality: String
    let headers: [String: String]
    let matched: Track?
    var preview: Bool { quality.lowercased().contains("фрагмент") || quality.lowercased().contains("preview") }

    init(url: URL, quality: String = "", headers: [String: String] = [:], matched: Track? = nil) {
        self.url = url
        self.quality = quality
        self.headers = headers
        self.matched = matched
    }
}

struct Playlist: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var title: String
    var items: [Track]
    var pinned = false
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var folded: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: Locale(identifier: "ru_RU"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }
}

extension Array where Element == Track {
    func unique() -> Self {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }

    func matching(_ text: String) -> Self {
        let terms = text.split(whereSeparator: \.isWhitespace).map { String($0).folded }
        guard !terms.isEmpty else { return self }
        return filter { track in
            let value = (track.artist + track.title + track.album).folded
            return terms.allSatisfy { value.contains($0) }
        }
    }
}

enum VideoEvent: String, Sendable {
    case playing, ended, failed
}

enum RXError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

func minutes(_ value: Double) -> String {
    let s = value.isFinite ? Int(max(0, min(value, 86_400_000))) : 0
    return String(format: "%d:%02d", s / 60, s % 60)
}
