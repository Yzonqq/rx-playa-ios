import Foundation

enum SearchCategory: String, CaseIterable, Sendable {
    case track, artist, album
}

struct SearchEntity: Identifiable, Hashable, Sendable {
    let source: Source
    let name: String
    let subtitle: String
    let link: URL
    var artwork: URL? = nil
    var id: String { link.absoluteString }
}

struct SearchBatch: Sendable {
    var items: [Track] = []
    var entities: [SearchEntity] = []
    var next: String?
    var error: String?
    var webArtists: [SearchEntity] = []
    var webAlbums: [SearchEntity] = []
}

/// Each search endpoint has its own cursor. VK and YouTube artists reuse
/// the video or track page, so tapping a filter never duplicates that request.
struct SearchLane: Hashable, Sendable {
    let source: Source
    let category: SearchCategory

    static func lanes(for provider: Source) -> [SearchLane] {
        let categories: [SearchCategory]
        switch provider {
        case .local: categories = []
        case .vk: categories = [.track]
        case .youtube: categories = [.track, .album]
        default: categories = SearchCategory.allCases
        }
        return categories.map { SearchLane(source: provider, category: $0) }
    }

    func supports(_ filter: SearchCategory) -> Bool {
        if category == filter { return true }
        return category == .track && (source == .vk || (source == .youtube && filter == .artist))
    }
}

struct SearchPage: Sendable {
    var items: [Track] = []
    var messages: [String] = []
    var artists: [SearchEntity] = []
    var albums: [SearchEntity] = []
    var videoLists: [SearchEntity] = []
    var cursors: [SearchLane: String] = [:]
    var visited: [SearchLane: Set<String>] = [:]
    var hasMore: Bool { !cursors.isEmpty }

    func hasMore(for category: SearchCategory) -> Bool {
        cursors.keys.contains { $0.supports(category) }
    }

    mutating func merge(_ page: SearchBatch, source: Source, category: SearchCategory) {
        if let message = page.error {
            messages.append(source.name + " · " + message)
            return
        }
        items += page.items
        artists += page.webArtists
        albums += page.webAlbums
        if category == .artist { artists += page.entities }
        if category == .album {
            if source == .youtube { videoLists += page.entities }
            else { albums += page.entities }
        }
        let lane = SearchLane(source: source, category: category)
        cursors[lane] = nil
        guard let next = page.next else { return }
        guard visited[lane, default: []].insert(next).inserted else {
            messages.append(source.name + " повторил страницу результатов.")
            return
        }
        cursors[lane] = next
    }

    mutating func deduplicate() {
        items = items.unique()
        var warnings = Set<String>()
        messages = messages.filter { warnings.insert($0).inserted }
        var ids = Set<String>()
        artists = artists.filter { ids.insert($0.id).inserted }
        ids.removeAll()
        albums = albums.filter { ids.insert($0.id).inserted }
        videoLists = videoLists.filter { ids.insert($0.id).inserted }
    }
}

extension Catalog {
    func search(_ query: String, source: Source?, local: [Track]) async -> SearchPage {
        await discover(query, source: source, local: local, category: .track)
    }

    /// A nil category requests all sections in parallel. Radio and matching
    /// request tracks alone and avoid spending quota on other sections.
    func discover(_ query: String, source: Source?, local: [Track], category: SearchCategory? = nil,
                  after previous: SearchPage? = nil,
                  progress: (@MainActor @Sendable (SearchPage) -> Void)? = nil) async -> SearchPage {
        let term = query.trimmed
        guard !term.isEmpty else { return SearchPage() }
        if (source == nil || source == .spotify), let key = PublicCatalog.spotifyID(term) {
            do {
                let hits = try await PublicCatalog.spotifyEmbed(key)
                return SearchPage(items: hits)
            } catch {
                return SearchPage(messages: ["Spotify · Не удалось прочитать публичную карточку трека."])
            }
        }
        let spotifyGuest = AccountIntegration.profile(.spotify) == nil
        let youtubeGuest = AccountIntegration.profile(.google) == nil && SocialHTTP.config("YouTubeAPIKey") == nil
        var result = previous ?? SearchPage()
        result.messages = []
        if previous == nil && (source == nil || source == .local) { result.items = local.matching(term) }
        let providers = Source.allCases.filter { provider in
            if provider == .local { return false }
            if let source, source != provider { return false }
            if let previous { return previous.cursors.keys.contains { $0.source == provider } }
            if source != nil { return true }
            switch provider {
            case .yandex, .soundcloud, .spotify, .youtube: return true
            case .vk: return Keychain.read("vk") != nil
            case .local: return false
            }
        }
        let lanes = providers.flatMap { SearchLane.lanes(for: $0) }.filter { lane in
            // Guest listing contains tracks, artists and albums in one DOM.
            if spotifyGuest && lane.source == .spotify && (lane.category != .track || previous != nil) { return false }
            if youtubeGuest && lane.source == .youtube && lane.category == .album { return false }
            if let previous, previous.cursors[lane] == nil { return false }
            if let category { return lane.supports(category) }
            return true
        }
        let batches = await withTaskGroup(of: (SearchLane, SearchBatch).self) { group in
            for lane in lanes {
                let cursor = previous?.cursors[lane]
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let batch = try await CatalogDeadline.run(10) {
                            if spotifyGuest && lane.source == .spotify {
                                return try await SpotifyWebSearch().search(term)
                            }
                            if lane.source == .spotify && lane.category == .track && cursor == nil {
                                do {
                                    return try await CatalogDeadline.run(4) {
                                        try await lookup(term, source: .spotify, category: .track, cursor: nil)
                                    }
                                } catch {
                                    try Task.checkCancellation()
                                    return try await SpotifyWebSearch().search(term)
                                }
                            }
                            return try await lookup(term, source: lane.source, category: lane.category, cursor: cursor)
                        }
                        return (lane, batch)
                    } catch {
                        return (lane, SearchBatch(error: error.localizedDescription))
                    }
                }
            }
            var values = [SearchLane: SearchBatch]()
            var partial = result
            for await (lane, batch) in group {
                if Task.isCancelled { group.cancelAll(); break }
                values[lane] = batch
                if let progress, values.count < lanes.count {
                    partial.merge(batch, source: lane.source, category: lane.category)
                    partial.deduplicate()
                    await progress(partial)
                }
            }
            return values
        }
        guard !Task.isCancelled else { return SearchPage() }
        for lane in lanes {
            if let page = batches[lane] { result.merge(page, source: lane.source, category: lane.category) }
        }
        result.deduplicate()
        return result
    }

    private func lookup(_ query: String, source: Source, category: SearchCategory,
                        cursor: String?) async throws -> SearchBatch {
        let position = Int(cursor ?? "") ?? 0
        switch source {
        case .local: return SearchBatch()
        case .yandex:
            if category != .track {
                return try await Self.yandexEntities(query, kind: category, page: position)
            }
            let page = try await yandex.searchPage(query, page: position)
            return SearchBatch(items: page.items, next: page.hasMore ? String(position + 1) : nil)
        case .vk:
            let page = try await vk.searchPage(query, offset: position)
            return SearchBatch(items: page.items, next: page.next.map { String($0) })
        case .soundcloud:
            if category != .track {
                let page = try await soundcloud.entities(query, albums: category == .album, cursor: cursor)
                return SearchBatch(entities: page.items, next: page.next)
            }
            let page = try await soundcloud.searchPage(query, cursor: cursor)
            return SearchBatch(items: page.items, next: page.next)
        case .spotify:
            return try await AccountIntegration.shared.spotifySearch(query, kind: category, offset: position)
        case .youtube:
            if category == .album {
                return try await AccountIntegration.shared.youtubePlaylists(query, cursor: cursor)
            }
            return try await AccountIntegration.shared.youtubeSearch(query, cursor: cursor)
        }
    }

    private static func yandexEntities(_ query: String, kind: SearchCategory, page: Int) async throws -> SearchBatch {
        typealias Row = SocialHTTP.Row
        let type = kind.rawValue
        let url = try SocialHTTP.makeURL("https://api.music.yandex.net/search", [
            "text": query, "type": type, "page": String(page), "nocorrect": "false"
        ])
        var request = URLRequest(url: url)
        request.setValue(SocialHTTP.config("YandexMusicClient") ?? Yandex.defaultClient,
                         forHTTPHeaderField: "X-Yandex-Music-Client")
        if let token = Keychain.read("yandex"), token.rangeOfCharacter(from: .newlines) == nil {
            request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
        }
        let root = try await SocialHTTP.json(request) as? Row
        guard let result = root?["result"] as? Row else { throw SocialHTTP.Failure.invalid }
        guard let group = result[type + "s"] as? Row,
              let rows = group["results"] as? [Row], !rows.isEmpty else { return SearchBatch() }
        let entities = rows.compactMap { row -> SearchEntity? in
            guard let id = SocialHTTP.text(row["id"]), UInt64(id) != nil,
                  let name = SocialHTTP.text(row[kind == .artist ? "name" : "title"]),
                  let link = URL(string: "https://music.yandex.ru/\(type)/\(id)") else { return nil }
            let artists = (row["artists"] as? [Row] ?? []).compactMap { SocialHTTP.text($0["name"]) }
            let cover = row["cover"] as? Row
            let original = SocialHTTP.text(row["coverUri"] ?? cover?["uri"])
            let image = original.flatMap { raw -> URL? in
                var path = raw.replacingOccurrences(of: "%%", with: "200x200")
                    .replacingOccurrences(of: "{size}", with: "200x200")
                for prefix in ["https://", "http://", "//"] where path.hasPrefix(prefix) {
                    path.removeFirst(prefix.count)
                    break
                }
                return SocialHTTP.https("https://" + path, hosts: ["yandex.net", "yandex.ru", "yandex.com"])
            }
            return SearchEntity(source: .yandex, name: name, subtitle: artists.joined(separator: ", "),
                                link: link, artwork: image)
        }
        let size = max(1, (group["perPage"] ?? group["per_page"]) as? Int ?? rows.count)
        let more = (group["total"] as? Int).map { $0 > 0 && page < ($0 - 1) / size } ?? (rows.count >= size)
        return SearchBatch(entities: entities, next: more ? String(page + 1) : nil)
    }

    func relatedSpotify(_ seed: Track) async -> [Track] {
        guard AccountIntegration.profile(.spotify) != nil, !seed.artist.trimmed.isEmpty else { return [] }
        let artist = seed.artist.replacingOccurrences(of: "\"", with: "")
        let page = await search("artist:\"\(artist)\"", source: .spotify, local: [])
        return page.items.filter { seed.signatures.isDisjoint(with: $0.signatures) }
    }

    func spotifyCharts() async throws -> [Track] {
        let id = AccountIntegration.spotifyChartID
        if AccountIntegration.profile(.spotify) != nil {
            do { return try await AccountIntegration.shared.spotifyTracks(.playlist(id)) }
            catch { try Task.checkCancellation() }
        }
        return try await PublicCatalog.spotifyEmbed(id, playlist: true)
    }
}
