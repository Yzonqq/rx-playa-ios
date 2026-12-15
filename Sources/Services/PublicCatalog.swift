import Foundation

/// Only public listing metadata is read. No session cookies, API credentials,
/// scripts, preview audio or playback URLs are taken from the page.
enum PublicCatalog {
    typealias Row = SocialHTTP.Row

    private static func page(_ url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpShouldHandleCookies = false
        request.setValue("RXPlaya-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await SocialRedirects.session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == url.host, data.count <= 8_000_000,
              let html = String(data: data, encoding: .utf8) else { throw SocialHTTP.Failure.invalid }
        return html
    }

    static func seconds(_ clock: String) -> Double {
        let parts = clock.trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return 0 }
        var result = 0
        for (index, part) in parts.enumerated() {
            guard (1...3).contains(part.count), let n = Int(part), n >= 0, index == 0 || n < 60 else { return 0 }
            result = result * 60 + n
        }
        return Double(result)
    }

    static func spotifyID(_ raw: String, kind: String = "track") -> String? {
        let prefix = "spotify:\(kind):"
        var id = raw
        if raw.hasPrefix(prefix) { id = String(raw.dropFirst(prefix.count)) }
        else if let url = URL(string: raw), SocialHTTP.safeURL(url), url.host == "open.spotify.com" {
            var pieces = url.path.split(separator: "/")
            if pieces.first?.hasPrefix("intl-") == true { pieces.removeFirst() }
            guard pieces.count == 2, pieces[0] == kind else { return nil }
            id = String(pieces[1])
        } else { return nil }
        guard id.utf8.count == 22,
              id.range(of: #"^[a-zA-Z0-9]{22}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    static func spotifyEmbed(_ id: String, playlist: Bool = false) async throws -> [Track] {
        let type = playlist ? "playlist" : "track"
        guard spotifyID("spotify:\(type):\(id)", kind: type) != nil else { throw SocialHTTP.Failure.invalid }
        let url = try SocialHTTP.makeURL("https://open.spotify.com/embed/\(type)/\(id)")
        return try parseEmbed(await page(url), id: id, type: type)
    }

    static func parseEmbed(_ html: String, id: String, type: String) throws -> [Track] {
        guard let marker = html.range(of: #"<script[^>]*\bid="__NEXT_DATA__"[^>]*>"#, options: .regularExpression),
              let end = html[marker.upperBound...].range(of: "</script>") else { throw SocialHTTP.Failure.invalid }
        let data = Data(html[marker.upperBound..<end.lowerBound].utf8)
        var entity = try JSONSerialization.jsonObject(with: data) as? Row
        for key in ["props", "pageProps", "state", "data", "entity"] { entity = entity?[key] as? Row }
        guard let row = entity, row["id"] as? String == id, row["type"] as? String == type else {
            throw SocialHTTP.Failure.invalid
        }
        let tracks = type == "playlist" ? (row["trackList"] as? [Row] ?? []) : [row]
        let result = tracks.compactMap { track -> Track? in
            guard let uri = track["uri"] as? String, let key = spotifyID(uri),
                  type == "playlist" || key == id,
                  let title = SocialHTTP.text(track["title"] ?? track["name"]) else { return nil }
            let artists = (track["artists"] as? [Row] ?? []).compactMap { SocialHTTP.text($0["name"]) }
            let artist = artists.isEmpty ? (SocialHTTP.text(track["subtitle"]) ?? "") : artists.joined(separator: ", ")
            let duration = SocialHTTP.seconds(track["duration"]) / 1000
            guard !artist.isEmpty, duration > 0 else { return nil }
            return Track(source: .spotify, key: key, title: title, artist: artist, duration: duration,
                         permalink: URL(string: "https://open.spotify.com/track/" + key))
        }
        guard !result.isEmpty else { throw SocialHTTP.Failure.invalid }
        return result
    }

    static func youtube(_ query: String) async throws -> SearchBatch {
        let url = try SocialHTTP.makeURL("https://www.youtube.com/results", ["search_query": query, "hl": "en"])
        return try videoPage(await page(url))
    }

    static func videoPage(_ html: String) throws -> SearchBatch {
        guard let start = html.range(of: #"(?:var\s+)?ytInitialData\s*=\s*(?=\{)"#, options: .regularExpression),
              let end = html[start.upperBound...].range(of: "</script>"),
              let brace = html[start.upperBound..<end.lowerBound].lastIndex(of: "}"),
              let data = String(html[start.upperBound...brace]).data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? Row,
              let contents = root["contents"] as? Row else {
            throw RXError.message("Открытый поиск YouTube недоступен. Подключите Google или укажите ключ YouTube Data API.")
        }
        return SearchBatch(items: youtubeTracks(contents))
    }

    static func youtubeTracks(_ contents: Row) -> [Track] {
        func label(_ value: Any?) -> String? {
            guard let item = value as? Row else { return nil }
            if let text = SocialHTTP.text(item["simpleText"]) { return text }
            let runs = item["runs"] as? [Row] ?? []
            return SocialHTTP.text(runs.compactMap { $0["text"] as? String }.joined())
        }
        var results = [Track]()
        func visit(_ node: Any, depth: Int) {
            guard depth < 16, results.count < 50, !Task.isCancelled else { return }
            if let rows = node as? [Any] {
                for row in rows { visit(row, depth: depth + 1) }
                return
            }
            guard let row = node as? Row else { return }
            if let video = row["videoRenderer"] as? Row {
                guard let id = video["videoId"] as? String, id.utf8.count == 11,
                      let title = label(video["title"]), let artist = label(video["ownerText"] ?? video["longBylineText"]),
                      let duration = label(video["lengthText"]), seconds(duration) > 0 else { return }
                let snippet = ["title": title, "channelTitle": artist]
                if var item = AccountIntegration.youtubeTrack(["id": ["videoId": id], "snippet": snippet],
                                                               seconds: seconds(duration)) {
                    item.artwork = URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
                    results.append(item)
                }
                return
            }
            for key in ["twoColumnSearchResultsRenderer", "singleColumnSearchResultsRenderer", "primaryContents",
                        "sectionListRenderer", "itemSectionRenderer", "contents"] {
                if let value = row[key] { visit(value, depth: depth + 1) }
            }
        }
        visit(contents, depth: 0)
        return results.unique()
    }
}
