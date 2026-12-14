import Foundation
import CryptoKit

actor SoundCloud {
    private typealias Row = SocialHTTP.Row
    private typealias Failure = SocialHTTP.Failure
    private static let api = "https://api.soundcloud.com"
    private static let publicAPI = "https://api-v2.soundcloud.com"
    private static let redirect = "rxmusic://oauth/soundcloud"
    private static let mediaDomains = ["soundcloud.com", "soundcloud.cloud", "sndcdn.com"]
    private static let connect = Failure.message("Подключите SoundCloud в настройках источников.")
    private static let unavailable = Failure.message("Этот трек недоступен для воспроизведения через SoundCloud.")
    private var verifier: String?
    private var refreshJob: Task<String, Error>?
    private var generation = UUID()

    // MARK: OAuth 2.1 using the existing Go broker

    private struct Credentials: Sendable {
        let access: String
        let refresh: String
        let expiry: Date
    }

    private static func broker(_ action: String, fields: [String: String]? = nil) async throws -> Row {
        guard let raw = SocialHTTP.config("RXMusicBackend"),
              let base = URL(string: raw), SocialHTTP.safeURL(base),
              base.query == nil, base.fragment == nil else {
            throw Failure.message("Для входа нужен HTTPS-адрес RXMusicBackend.")
        }
        let url = base.appendingPathComponent("api/integrations/soundcloud").appendingPathComponent(action)
        var request = URLRequest(url: url)
        if let fields {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(fields)
        }
        guard let row = try await SocialHTTP.json(request) as? Row else { throw Failure.invalid }
        return row
    }

    static func pkceChallenge(_ verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func loginURL(state: String) async throws -> URL {
        let config = try await Self.broker("config")
        guard config["configured"] as? Bool == true,
              let id = SocialHTTP.text(config["clientId"]),
              config["redirectUri"] as? String == Self.redirect, !state.isEmpty else {
            throw Failure.message("На сервере RX Playa не настроен вход в SoundCloud.")
        }
        let proof = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        verifier = proof
        return try SocialHTTP.makeURL("https://secure.soundcloud.com/authorize", [
            "client_id": id, "redirect_uri": Self.redirect, "response_type": "code",
            "code_challenge": Self.pkceChallenge(proof), "code_challenge_method": "S256",
            "state": state, "display": "popup"
        ])
    }

    private static func tokens(_ action: String, fields: [String: String]) async throws -> Credentials {
        let row = try await broker(action, fields: fields)
        let ttl = SocialHTTP.seconds(row["expires_in"])
        guard let access = SocialHTTP.text(row["access_token"]),
              let refresh = SocialHTTP.text(row["refresh_token"]), ttl > 0 else { throw Failure.invalid }
        return Credentials(access: access, refresh: refresh, expiry: Date().addingTimeInterval(ttl))
    }

    private func persist(_ result: Credentials) throws {
        try Keychain.write(result.refresh, for: "soundcloud.refresh")
        try Keychain.write(String(result.expiry.timeIntervalSince1970), for: "soundcloud.expiry")
        try Keychain.write(result.access, for: "soundcloud")
    }

    /// The caller validates the exact callback URI and state before passing the code.
    func complete(code: String) async throws {
        guard let proof = verifier, !code.isEmpty else { throw Failure.invalid }
        verifier = nil
        let current = generation
        let result = try await Self.tokens("exchange", fields: ["code": code, "codeVerifier": proof])
        guard current == generation else { throw CancellationError() }
        generation = UUID()
        refreshJob?.cancel()
        refreshJob = nil
        try persist(result)
    }

    private func token(rejected: String? = nil) async throws -> String {
        guard let token = Keychain.read("soundcloud") else { throw Self.connect }
        if let rejected, rejected != token { return token }
        if rejected == nil {
            if let raw = Keychain.read("soundcloud.expiry"), let expiry = Double(raw) {
                if expiry > Date().timeIntervalSince1970 + 60 { return token }
            } else { return token }
        }
        // The broker rotates refresh tokens. Concurrent searches and playback
        // must await the same exchange even while this actor is suspended.
        if let refreshJob { return try await refreshJob.value }
        guard let saved = Keychain.read("soundcloud.refresh") else { throw Self.connect }
        let current = generation
        let job = Task<String, Error> {
            defer { if current == self.generation { self.refreshJob = nil } }
            let pair = try await Self.tokens("refresh", fields: ["refreshToken": saved])
            guard current == self.generation else { throw CancellationError() }
            try self.persist(pair)
            return pair.access
        }
        refreshJob = job
        return try await job.value
    }

    func logout() async {
        generation = UUID()
        refreshJob?.cancel()
        refreshJob = nil
        verifier = nil
        let token = Keychain.read("soundcloud")
        for key in ["soundcloud", "soundcloud.refresh", "soundcloud.expiry"] {
            try? Keychain.write(nil, for: key)
        }
        if let token, let url = URL(string: Self.api + "/disconnect") {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
            _ = try? await SocialHTTP.json(request)
        }
    }

    // MARK: Transport

    private enum Mode {
        case account, publicCatalog
        var root: String { self == .account ? SoundCloud.api : SoundCloud.publicAPI }
    }

    private var mode: Mode {
        Keychain.read("soundcloud") == nil ? .publicCatalog : .account
    }

    private func endpoint(_ mode: Mode, _ path: String, _ query: [String: String] = [:]) throws -> URL {
        try SocialHTTP.makeURL(mode.root + "/" + path, query)
    }

    private func request(_ url: URL, mode: Mode, method: String = "GET") async throws -> Any {
        guard SocialHTTP.safeURL(url), let host = url.host?.lowercased() else { throw Failure.invalid }
        var request = URLRequest(url: url)
        switch mode {
        case .account:
            guard host == "api.soundcloud.com" else { throw Failure.invalid }
            let value = try await token()
            request.setValue("OAuth " + value, forHTTPHeaderField: "Authorization")
        case .publicCatalog:
            guard host == "api-v2.soundcloud.com" || host == "api-media.soundcloud.com" ||
                    host.hasSuffix(".api-media.soundcloud.com"), method == "GET" else { throw Failure.invalid }
            guard let client = SocialHTTP.config("SoundCloudPublicClientID") else { throw Self.connect }
            request.url = try SocialHTTP.makeURL(url.absoluteString, ["client_id": client])
        }
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let current = generation
        var retry = 0
        var refreshed = false
        while true {
            try Task.checkCancellation()
            guard current == generation else { throw CancellationError() }
            do {
                let data = try await SocialHTTP.json(request)
                guard current == generation else { throw CancellationError() }
                return data
            } catch Failure.status(let code) {
                if code == 401, mode == .account, !refreshed {
                    refreshed = true
                    let previous = request.value(forHTTPHeaderField: "Authorization")?.dropFirst(6)
                    let updated = try await token(rejected: previous.map { String($0) })
                    request.setValue("OAuth " + updated, forHTTPHeaderField: "Authorization")
                } else if method == "GET", retry < 2, code == 429 || (500...599).contains(code) {
                    retry += 1
                    try await Task.sleep(nanoseconds: UInt64(retry) * 300_000_000)
                } else { throw Failure.status(code) }
            }
        }
    }

    private func get(_ mode: Mode, _ path: String, _ query: [String: String] = [:]) async throws -> Row {
        let url = try endpoint(mode, path, query)
        guard let row = try await request(url, mode: mode) as? Row else { throw Failure.invalid }
        return row
    }

    static func nextPage(_ raw: String, after current: URL) throws -> URL {
        guard let next = URL(string: raw), SocialHTTP.safeURL(next), next.host == current.host,
              next.path == current.path ||
                (current.host == "api.soundcloud.com" && current.path == "/me/playlists" && next.path == "/playlists")
        else { throw Failure.invalid }
        return next
    }

    /// A rotating client_id or a different query order does not identify a new page.
    static func pageKey(_ url: URL) throws -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw Failure.invalid }
        parts.fragment = nil
        let query = (parts.queryItems ?? []).filter { $0.name != "client_id" }.sorted {
            if $0.name == $1.name { return ($0.value ?? "") < ($1.value ?? "") }
            return $0.name < $1.name
        }
        parts.queryItems = query.isEmpty ? nil : query
        guard let key = parts.string else { throw Failure.invalid }
        return key
    }

    private func collect(_ mode: Mode, _ path: String, _ query: [String: String] = [:],
                         limit: Int? = nil) async throws -> [Row] {
        var parameters = query
        parameters["linked_partitioning"] = "true"
        let pageSize = min(limit ?? 100, 100)
        parameters["limit"] = String(pageSize)
        var url = try endpoint(mode, path, parameters)
        let owner = generation
        var pages = Set<String>()
        var arraySignatures = Set<[String]>()
        var items: [Row] = []
        while true {
            try Task.checkCancellation()
            guard owner == generation else { throw CancellationError() }
            guard pages.insert(try Self.pageKey(url)).inserted else {
                throw Failure.message("SoundCloud повторил страницу. Импорт остановлен, чтобы избежать дубликатов.")
            }
            let result = try await request(url, mode: mode)
            let root = result as? Row
            guard let rows = root?["collection"] as? [Row] ?? result as? [Row] else { throw Failure.invalid }
            items.append(contentsOf: rows)
            if let limit, items.count >= limit { break }
            if let next = SocialHTTP.text(root?["next_href"]) {
                url = try Self.nextPage(next, after: url)
                continue
            }
            // Older API responses are plain arrays or omit next_href. Only
            // attempt offset paging on a full array or a reported remaining count.
            let more = (root?["total_results"] as? Int).map { items.count < $0 }
                ?? (root == nil && rows.count == pageSize)
            guard more, !rows.isEmpty else { break }
            let signature = rows.map { row -> String in
                let item = row["track"] as? Row ?? row
                return SocialHTTP.text(item["urn"]) ?? SocialHTTP.text(item["id"]) ?? ""
            }
            guard arraySignatures.insert(signature).inserted else {
                throw Failure.message("SoundCloud повторил страницу. Импорт остановлен.")
            }
            parameters["offset"] = String(items.count)
            url = try endpoint(mode, path, parameters)
        }
        if let limit { return Array(items.prefix(limit)) }
        return items
    }

    // MARK: Library, search and radio

    private static func urn(_ row: Row, type: String) -> String? {
        let prefix = "soundcloud:\(type):"
        guard let value = SocialHTTP.text(row["urn"]) ?? SocialHTTP.text(row["id"]) else { return nil }
        let digits = value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
        guard UInt64(digits) != nil else { return nil }
        return prefix + digits
    }

    static func track(_ row: [String: Any]) -> Track? {
        let raw = (row["track"] as? Row) ?? row
        guard let urn = urn(raw, type: "tracks"), let title = SocialHTTP.text(raw["title"]) else { return nil }
        let uploader = raw["user"] as? Row
        let publisher = raw["publisher_metadata"] as? Row
        let link = SocialHTTP.https(raw["permalink_url"], hosts: ["soundcloud.com"])
        let artist = SocialHTTP.text(raw["metadata_artist"]) ?? SocialHTTP.text(publisher?["artist"])
            ?? SocialHTTP.text(uploader?["username"]) ?? "SoundCloud"
        let image = SocialHTTP.text(raw["artwork_url"]) ?? SocialHTTP.text(uploader?["avatar_url"])
        let cover = image?.replacingOccurrences(of: "-large.", with: "-t500x500.")
        let artwork = SocialHTTP.https(cover, hosts: mediaDomains)
        return Track(source: .soundcloud, key: urn, title: title, artist: artist,
                     album: SocialHTTP.text(publisher?["album_title"]) ?? "",
                     duration: SocialHTTP.seconds(raw["duration"]) / 1000, artwork: artwork,
                     permalink: link, isrc: SocialHTTP.text(raw["isrc"]) ?? SocialHTTP.text(publisher?["isrc"]),
                     bpm: SocialHTTP.bpm(raw["bpm"]) ?? SocialHTTP.bpm(publisher?["bpm"]),
                     instrumental: (raw["instrumental"] ?? publisher?["is_instrumental"]) as? Bool,
                     languageCode: SocialHTTP.text(raw["language_code"] ?? publisher?["language_code"]))
    }

    func account() async throws -> String {
        let me = try await get(.account, "me")
        guard Self.urn(me, type: "users") != nil else { throw Failure.invalid }
        return SocialHTTP.text(me["username"]) ?? "SoundCloud"
    }

    func search(_ query: String) async throws -> [Track] {
        try await searchPage(query).items
    }

    func searchPage(_ query: String, cursor: String? = nil) async throws -> (items: [Track], next: String?) {
        let page = try await results(query, resource: "tracks", cursor: cursor)
        return (page.items.compactMap(Self.track).unique(), page.next)
    }

    func entities(_ query: String, albums: Bool, cursor: String?) async throws -> (items: [SearchEntity], next: String?) {
        let resource = albums ? "playlists" : "users"
        let page = try await results(query, resource: resource, cursor: cursor)
        let entities = page.items.compactMap { row -> SearchEntity? in
            if albums, row["is_album"] as? Bool != true,
               !["album", "ep", "single", "compilation"].contains(SocialHTTP.text(row["set_type"])?.lowercased() ?? "") {
                return nil
            }
            guard let name = SocialHTTP.text(row[albums ? "title" : "username"]),
                  let link = SocialHTTP.https(row["permalink_url"], hosts: ["soundcloud.com"]) else { return nil }
            let user = row["user"] as? Row
            let image = SocialHTTP.text(row[albums ? "artwork_url" : "avatar_url"])
            let cover = image?.replacingOccurrences(of: "-large.", with: "-t200x200.")
            return SearchEntity(source: .soundcloud, name: name,
                                subtitle: SocialHTTP.text(user?["username"]) ?? "", link: link,
                                artwork: SocialHTTP.https(cover, hosts: Self.mediaDomains))
        }
        return (entities, page.next)
    }

    private func results(_ query: String, resource: String, cursor: String?) async throws -> (items: [Row], next: String?) {
        guard !query.trimmed.isEmpty else { return ([], nil) }
        let selected = mode
        let path = selected == .account ? resource : "search/" + resource
        var fields = ["q": query.trimmed, "offset": "0", "limit": "50", "linked_partitioning": "true"]
        if resource == "playlists" { fields["show_tracks"] = "false" }
        let first = try endpoint(selected, path, fields)
        let url = try cursor.map { try Self.nextPage($0, after: first) } ?? first
        let raw = try await request(url, mode: selected)
        let root = raw as? Row
        guard let rows = root?["collection"] as? [Row] ?? raw as? [Row] else { throw Failure.invalid }
        if let next = SocialHTTP.text(root?["next_href"]) {
            let key = try Self.pageKey(Self.nextPage(next, after: url))
            guard key != (try Self.pageKey(url)) else { throw Failure.message("SoundCloud повторил страницу.") }
            return (rows, key)
        }
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let offset = Int(params?.first { $0.name == "offset" }?.value ?? "") ?? 0
        let (position, overflow) = offset.addingReportingOverflow(rows.count)
        let more = (root?["total_results"] as? Int).map { position < $0 } ?? (root == nil && rows.count == 50)
        guard !rows.isEmpty, more, !overflow else { return (rows, nil) }
        fields["offset"] = String(position)
        let next = try endpoint(selected, path, fields)
        return (rows, try Self.pageKey(next))
    }

    func stationSeeds() async throws -> [Track] {
        let rows = try await collect(.account, "me/likes/tracks", limit: 30)
        return rows.compactMap(Self.track).unique()
    }

    func likes() async throws -> [Track] {
        let rows = try await collect(.account, "me/likes/tracks")
        return rows.compactMap(Self.track).unique()
    }

    func setLiked(_ track: Track, liked: Bool) async throws {
        guard track.source == .soundcloud, let id = Self.urn(["urn": track.key], type: "tracks") else {
            throw Failure.invalid
        }
        let url = try endpoint(.account, "likes/tracks/\(id)")
        _ = try await request(url, mode: .account, method: liked ? "POST" : "DELETE")
    }

    func playlists() async throws -> [RemoteList] {
        let items = try await collect(.account, "me/playlists", ["show_tracks": "false"])
        return items.compactMap { row -> RemoteList? in
            guard let id = Self.urn(row, type: "playlists"), let title = SocialHTTP.text(row["title"])
            else { return nil }
            return RemoteList(id: id, title: title)
        }
    }

    func tracks(_ list: RemoteList) async throws -> [Track] {
        guard let id = Self.urn(["urn": list.id], type: "playlists") else { throw Failure.invalid }
        let rows = try await collect(.account, "playlists/\(id)/tracks")
        return rows.compactMap(Self.track)
    }

    func related(_ track: Track) async throws -> [Track] {
        guard track.source == .soundcloud, let id = Self.urn(["urn": track.key], type: "tracks") else {
            throw Failure.invalid
        }
        if mode == .publicCatalog { return try await search(track.artist) }
        let rows = try await collect(.account, "tracks/\(id)/related", limit: 50)
        return rows.compactMap(Self.track).unique()
    }

    // MARK: Import track, playlist and profile links

    private func canonicalURL(_ raw: String) async throws -> URL {
        guard var url = SocialHTTP.https(raw, hosts: ["soundcloud.com"]) else {
            throw Failure.message("Нужна HTTPS-ссылка на soundcloud.com.")
        }
        for _ in 0..<5 where url.host == "on.soundcloud.com" {
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            let (_, response) = try await SocialRedirects.session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  let target = SocialHTTP.https(http.value(forHTTPHeaderField: "Location"), hosts: ["soundcloud.com"])
            else { throw Failure.invalid }
            url = target
        }
        let parts = url.path.split(separator: "/")
        if parts.count == 2, ["sets", "likes"].contains(String(parts[1])) {
            url = url.deletingLastPathComponent()
        }
        return url
    }

    func importLink(_ link: String) async throws -> [Track] {
        let url = try await canonicalURL(link)
        let selected = mode
        let root = try await get(selected, "resolve", ["url": url.absoluteString])
        switch SocialHTTP.text(root["kind"]) {
        case "track":
            guard let item = Self.track(root) else { throw Failure.invalid }
            return [item]
        case "user":
            guard let urn = Self.urn(root, type: "users"), let id = urn.split(separator: ":").last else {
                throw Failure.invalid
            }
            let path = selected == .account ? "users/\(urn)/likes/tracks" : "users/\(id)/likes"
            let rows = try await collect(selected, path)
            return rows.compactMap(Self.track).unique()
        case "playlist", "system-playlist":
            if selected == .account, let id = Self.urn(root, type: "playlists") {
                return try await tracks(RemoteList(id: id, title: SocialHTTP.text(root["title"]) ?? "SoundCloud"))
            }
            guard let items = root["tracks"] as? [Row] else { throw Failure.invalid }
            return try await hydrate(items, mode: selected)
        default:
            throw Failure.message("Не удалось распознать трек, плейлист или профиль SoundCloud.")
        }
    }

    private func hydrate(_ raw: [Row], mode: Mode) async throws -> [Track] {
        let order = raw.compactMap { Self.urn($0, type: "tracks") }
        var values = Dictionary(uniqueKeysWithValues: raw.compactMap(Self.track).unique().map { ($0.key, $0) })
        var seen = Set<String>()
        let missing = order.filter { values[$0] == nil && seen.insert($0).inserted }
        for start in stride(from: 0, to: missing.count, by: 50) {
            let group = missing[start..<min(start + 50, missing.count)]
            let ids = group.compactMap { $0.split(separator: ":").last }.joined(separator: ",")
            let url = try endpoint(mode, "tracks", ["ids": ids])
            let result = try await request(url, mode: mode)
            let rows = (result as? [Row]) ?? ((result as? Row)?["collection"] as? [Row]) ?? []
            for item in rows.compactMap(Self.track) { values[item.key] = item }
        }
        return order.compactMap { values[$0] }
    }

    // MARK: Streaming

    private static let officialFormats = [
        ("hls_aac_256_url", "AAC · 256 Кбит/с"),
        ("hls_aac_160_url", "AAC · 160 Кбит/с"),
        ("hls_mp3_128_url", "MP3 · 128 Кбит/с"),
        ("hls_aac_96_url", "AAC · 96 Кбит/с"),
        ("preview_mp3_128_url", "MP3 · фрагмент")
    ]

    static func streams(_ row: [String: Any]) -> [Stream] {
        officialFormats.compactMap { field, quality -> Stream? in
            guard let url = SocialHTTP.https(row[field], hosts: mediaDomains) else { return nil }
            return Stream(url: url, quality: quality)
        }
    }

    /// Some API responses contain an authenticated 302, others already contain
    /// a signed CDN link. Never pass the SoundCloud token to AVFoundation or a CDN.
    private func resolveRedirect(_ stream: Stream) async throws -> Stream {
        guard stream.url.host == "api.soundcloud.com" else { return stream }
        guard stream.url.path.hasPrefix("/tracks/"), stream.url.path.contains("/streams/") else {
            throw Failure.invalid
        }
        var value = try await token()
        for attempt in 0...1 {
            var request = URLRequest(url: stream.url)
            request.setValue("OAuth " + value, forHTTPHeaderField: "Authorization")
            let (_, response) = try await SocialRedirects.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
            if http.statusCode == 401, attempt == 0 {
                value = try await token(rejected: value)
                continue
            }
            guard (300...399).contains(http.statusCode),
                  let url = SocialHTTP.https(http.value(forHTTPHeaderField: "Location"), hosts: Self.mediaDomains),
                  url.host != "api.soundcloud.com" else { throw Self.unavailable }
            return Stream(url: url, quality: stream.quality)
        }
        throw Self.unavailable
    }

    func stream(_ track: Track) async throws -> Stream {
        guard track.source == .soundcloud, let id = Self.urn(["urn": track.key], type: "tracks") else {
            throw Failure.invalid
        }
        if mode == .publicCatalog {
            let link = SocialHTTP.https(track.permalink?.absoluteString, hosts: ["soundcloud.com"])
            return try await publicStream(link, expected: id)
        }
        let row = try await get(.account, "tracks/\(id)/streams")
        var last: Error = Self.unavailable
        for stream in Self.streams(row) {
            do {
                return try await resolveRedirect(stream)
            } catch {
                try Task.checkCancellation()
                last = error
            }
        }
        throw last
    }

    private func publicStream(_ link: URL?, expected: String) async throws -> Stream {
        let root: Row
        if let link {
            root = try await get(.publicCatalog, "resolve", ["url": link.absoluteString])
        } else {
            // Listen Together shares only stable IDs, never a peer's private URL.
            guard let id = expected.split(separator: ":").last else { throw Failure.invalid }
            let url = try endpoint(.publicCatalog, "tracks", ["ids": String(id)])
            let rows = try await request(url, mode: .publicCatalog) as? [Row]
            guard let row = rows?.first else { throw Self.unavailable }
            root = row
        }
        let policy = SocialHTTP.text(root["policy"])?.uppercased() ?? ""
        guard Self.urn(root, type: "tracks") == expected, root["kind"] as? String == "track",
              root["streamable"] as? Bool != false, !["BLOCK", "SNIP"].contains(policy),
              let media = root["media"] as? Row, let rows = media["transcodings"] as? [Row]
        else { throw Self.unavailable }
        let formats = [("aac_256k", "AAC · 256 Кбит/с"), ("aac_160k", "AAC · 160 Кбит/с"),
                       ("mp3_128", "MP3 · 128 Кбит/с"), ("aac_96k", "AAC · 96 Кбит/с"), ("abr_sq", "HLS")]
        var fields: [String: String] = [:]
        fields["track_authorization"] = SocialHTTP.text(root["track_authorization"])
        for (prefix, quality) in formats {
            for row in rows {
                guard let format = row["format"] as? Row, format["protocol"] as? String == "hls",
                      SocialHTTP.text(row["preset"])?.hasPrefix(prefix) == true,
                      let url = SocialHTTP.https(row["url"], hosts: ["api-v2.soundcloud.com", "api-media.soundcloud.com"])
                else { continue }
                try Task.checkCancellation()
                do {
                    let target = try SocialHTTP.makeURL(url.absoluteString, fields)
                    let result = try await request(target, mode: .publicCatalog) as? Row
                    if let media = SocialHTTP.https(result?["url"], hosts: Self.mediaDomains) {
                        return Stream(url: media, quality: quality)
                    }
                } catch { try Task.checkCancellation() }
            }
        }
        throw Self.unavailable
    }
}
