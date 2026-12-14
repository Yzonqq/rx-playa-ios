import Foundation

struct ArtistCard: Hashable, Identifiable, Sendable {
    let name: String
    var catalogID: String?
    var picture: URL?
    var cover: Track?
    var id: String { name.folded }
}

struct ArtistRadio: Sendable {
    var artist: ArtistCard
    var similar: [ArtistCard]
    var popular: [Track]
}

/// Build the feed from the library snapshot. Don't send local filenames, artist
/// names or account information to a different catalogue for recommendations.
struct HomeFeed: Sendable {
    var discoveries: [Track] = []
    var replay: [Track] = []
    var circle: [ArtistCard] = []
    var seed: ArtistCard?
    var playlists: [Playlist] = []

    static func make(library: Library, chart: [Track]) -> HomeFeed {
        let local = (library.files + library.favorites + library.recent + library.lists.flatMap(\.items)).unique()
        let blocked = Set(library.disliked.flatMap(\.signatures))
        let allowed = local.filter { blocked.isDisjoint(with: $0.signatures) }
        let liked = Set(library.favorites.map(\.id))
        let recent = Set(library.recent.prefix(8).map(\.id))
        let known = Set((library.favorites + library.recent.prefix(8)).flatMap(\.signatures))
        var weight: [String: Int] = [:]
        for song in allowed {
            let artist = song.artist.folded
            guard !artist.isEmpty else { continue }
            let count = min(20, library.plays[song.id, default: 0])
            weight[artist, default: 0] += count + (liked.contains(song.id) ? 5 : 0) + (recent.contains(song.id) ? 2 : 0)
        }

                let scoredRanked: [(Int, Int, Track)] = allowed.enumerated().map { pair -> (Int, Int, Track) in
            let count: Int = min(20, library.plays[pair.element.id, default: 0])
            let bonus: Int = liked.contains(pair.element.id) ? 4 : 0
            let score: Int = count * 5 + bonus
            return (score, pair.offset, pair.element)
        }
        let sortedRanked: [(Int, Int, Track)] = scoredRanked.sorted { a, b in
            if a.0 == b.0 { return a.1 < b.1 }
            return a.0 > b.0
        }
        let ranked: [Track] = sortedRanked.map { $0.2 }


        let songs = (allowed + chart).unique()
        let choices = songs.enumerated().compactMap { pair -> (Int, Int, Track)? in
            let track = pair.element
            let keys = track.signatures
            guard known.isDisjoint(with: keys), blocked.isDisjoint(with: keys) else { return nil }
            let score = weight[track.artist.folded, default: 0]
            if score == 0 && track.source != .local { return nil }
            return (score, pair.offset, track)
                }.sorted { a, b in
            if a.0 == b.0 { return a.1 < b.1 }
            return a.0 > b.0
        }


        var seen = Set<String>()
        var artists = [ArtistCard]()
        for track in ranked + chart {
            if artists.count == 14 { break }
            let name = track.artist.components(separatedBy: ", ").first ?? track.artist
            guard !name.folded.isEmpty, blocked.isDisjoint(with: track.signatures),
                  seen.insert(name.folded).inserted else { continue }
            artists.append(ArtistCard(name: name, picture: track.artwork, cover: track))
        }
        let favoriteArtist = artists.first { card in
            guard let track = card.cover, track.source == .yandex else { return false }
            return liked.contains(track.id) || recent.contains(track.id) || library.plays[track.id] != nil
        }
        var result = HomeFeed()
        result.discoveries = WavePlan.candidates(choices.map { $0.2 }, denied: library.disliked,
                                                queued: [], history: [], memory: 0, limit: 24)
        result.replay = Array(ranked.filter { library.plays[$0.id, default: 0] > 0 || liked.contains($0.id) }.prefix(24))
        result.circle = Array(artists.prefix(10))
        result.seed = favoriteArtist ?? artists.first { $0.cover?.source == .yandex }
        result.playlists = library.lists.sorted { $0.pinned && !$1.pinned }
        return result
    }
}
