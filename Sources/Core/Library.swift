import Foundation

struct Library: Codable, Sendable {
    var files: [Track] = []
    var favorites: [Track] = []
    var disliked: [Track] = []
    var recent: [Track] = []
    var plays: [String: Int] = [:]
    var lists: [Playlist] = []
    var queries: [String] = []
    var offsets: [String: Double] = [:]
    var automaticCopies: Set<String>?
    var lastQueue: [Track] = []
    var lastIndex = 0
    var all: [Track] { (files + favorites + lists.flatMap(\.items) + recent).unique() }

    mutating func record(_ track: Track) {
        recent.removeAll { $0.id == track.id }
        recent.insert(track, at: 0)
        if recent.count > 500 { recent.removeLast() }
        plays[track.id, default: 0] += 1
    }

    mutating func addLikes(_ items: [Track]) {
        // Preserve the server's sequence. Prepending one item at a time inverts it.
        favorites = (items + favorites).unique()
        let liked = Set(items.flatMap(\.signatures))
        disliked.removeAll { !liked.isDisjoint(with: $0.signatures) }
    }

    mutating func block(_ track: Track) {
        disliked = ([track] + disliked).unique()
        favorites.removeAll { !$0.signatures.isDisjoint(with: track.signatures) }
    }

    mutating func replace(_ track: Track) {
        func updated(_ rows: [Track]) -> [Track] { rows.map { $0.id == track.id ? track : $0 } }
        files = updated(files)
        favorites = updated(favorites)
        recent = updated(recent)
        for i in lists.indices { lists[i].items = updated(lists[i].items) }
        lastQueue = updated(lastQueue)
    }

    static var url: URL {
        URL.applicationSupportDirectory.appending(path: "RXLibrary.json")
    }
    static func read() throws -> Library {
        guard FileManager.default.fileExists(atPath: url.path) else { return Library() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}

actor LibraryWriter {
    private var revision = 0
    func save(_ value: Library, revision next: Int) throws {
        guard next > revision else { return }
        let url = Library.url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        revision = next
    }
}

struct WavePlan {
    /// A finite offline library can be smaller than the configured window. In that case
    /// admit the least recently heard recording only after every alternative has played.
    static func refill(_ tracks: [Track], denied: [Track], queued: [Track], history: [Track],
                       memory: Int, limit: Int = 20, preserveOrder: Bool = false) -> [Track] {
        let fresh = candidates(tracks, denied: denied, queued: queued, history: history,
                               memory: memory, limit: limit, preserveOrder: preserveOrder)
        guard fresh.isEmpty, queued.count <= 1, limit > 0 else { return fresh }
        let eligible = candidates(tracks, denied: denied, queued: queued, history: [],
                                  memory: 0, limit: tracks.count)
        var byKey = [String: Track]()
        for track in eligible {
            for key in track.signatures { byKey[key] = track }
        }
        for previous in history.prefix(max(0, memory)).reversed() {
            if let track = previous.signatures.compactMap({ byKey[$0] }).first { return [track] }
        }
        return []
    }

    static func candidates(_ tracks: [Track], denied: [Track], queued: [Track],
                           history: [Track], memory: Int, limit: Int = 20, preserveOrder: Bool = false) -> [Track] {
        guard limit > 0 else { return [] }
        var avoid = Set((denied + queued).flatMap(\.signatures))
        let recent = Set(history.prefix(max(0, memory)).flatMap(\.signatures))
        if preserveOrder {
            var ordered = [Track]()
            for item in tracks {
                let keys = item.signatures
                guard keys.isDisjoint(with: avoid), keys.isDisjoint(with: recent) else { continue }
                ordered.append(item)
                avoid.formUnion(keys)
                if ordered.count >= limit { break }
            }
            return ordered
        }
        var groups: [String: [Track]] = [:]
        var artists = [String]()
        for track in tracks {
            let keys = track.signatures
            guard keys.isDisjoint(with: avoid), keys.isDisjoint(with: recent) else { continue }
            avoid.formUnion(keys)
            let artist = track.artist.folded
            if groups[artist] == nil { artists.append(artist) }
            groups[artist, default: []].append(track)
        }
        var result = [Track]()
        while !artists.isEmpty && result.count < limit {
            for artist in artists where result.count < limit {
                if let song = groups[artist]?.first {
                    result.append(song)
                    groups[artist]?.removeFirst()
                }
            }
            artists.removeAll { groups[$0]?.isEmpty != false }
        }
        return result
    }
}
