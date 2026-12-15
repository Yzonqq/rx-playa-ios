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
    private let publicClient: SoundCloudPublicClient

    init(publicClient: SoundCloudPublicClient = .shared) {
        self.publicClient = publicClient
    }

    // MARK: OAuth 2.1 using the existing Go broker

    private struct Credentials: Sendable {
        let access: String
        let refresh: String
        let expiry: Date
    }

    private static func broker(_ action: String, fields: [String: String]? = nil) async throws -> sending Row {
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

    private func publicResponse(_ url: URL) async throws -> SoundCloudPublicClient.Response {
        let current = generation
        let result = try await publicClient.response(for: url, configured: SocialHTTP.config("SoundCloudPublicClientID"))
        guard current == generation else { throw CancellationError() }
        return result
    }

    private func request(_ url: URL, mode: Mode, method: String = "GET") async throws -> Any {
        guard SocialHTTP.safeURL(url), !SocialHTTP.hasCredentials(url) else { throw Failure.invalid }
        if mode == .publicCatalog {
            guard method == "GET" else { throw Failure.invalid }
            let response = try await publicResponse(url)
            guard (200...299).contains(response.status) else { throw Failure.status(response.status) }
            return try JSONSerialization.jsonObject(with: response.data)
        }
        guard url.host?.lowercased() == "api.soundcloud.com" else { throw Failure.invalid }
        let current = generation
        var value = try await token()
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue(SocialHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var retry = 0
        var refreshed = false
        while true {
            try Task.checkCancellation()
            guard current == generation else { throw CancellationError() }
            request.setValue("OAuth " + value, forHTTPHeaderField: "Authorization")
            do {
                let data = try await SocialHTTP.json(request)
                guard current == generation else { throw CancellationError() }
                return data
            } catch Failure.status(let code) {
                guard current == generation else { throw CancellationError() }
                if code == 401, !refreshed {
                    refreshed = true
                    value = try await token(rejected: value)
                } else if method == "GET", retry < 2, (500...599).contains(code) {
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
                     duration: max(SocialHTTP.seconds(raw["duration"]), SocialHTTP.seconds(raw["full_duration"])) / 1000,
                     artwork: artwork,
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
        ("http_mp3_128_url", "MP3 · 128 Кбит/с"),
        ("hls_mp3_128_url", "MP3 · 128 Кбит/с"),
        ("hls_aac_96_url", "AAC · 96 Кбит/с"),
        ("preview_mp3_128_url", "MP3 · фрагмент")
    ]

    static func streams(_ row: [String: Any]) -> [Stream] {
        officialFormats.compactMap { field, quality -> Stream? in
            guard let url = SocialHTTP.https(row[field], hosts: mediaDomains),
                  !SocialHTTP.hasCredentials(url) else { return nil }
            return Stream(url: url, quality: field.hasPrefix("hls_") ? quality + " · HLS" : quality)
        }
    }

    static func mediaURL(_ value: Any?, hls: Bool) -> URL? {
        guard let url = SocialHTTP.https(value, hosts: ["sndcdn.com", "soundcloud.cloud", "media.soundcloud.com"]),
              !url.path.isEmpty, url.path != "/", !SocialHTTP.hasCredentials(url),
              !url.absoluteString.lowercased().contains("track_authorization=") else { return nil }
        let ext = url.pathExtension.lowercased()
        if hls { return ext == "m3u8" ? url : nil }
        return ["m3u8", "m3u", "mpd", "html", "js", "json", "txt"].contains(ext) ? nil : url
    }

    /// Some API responses contain an authenticated 302, others already contain
    /// a signed CDN link. Never pass the SoundCloud token to AVFoundation or a CDN.
    private func resolveRedirect(_ stream: Stream) async throws -> Stream {
        let hls = stream.quality.contains("HLS")
        guard stream.url.host?.lowercased() == "api.soundcloud.com" else {
            guard Self.mediaURL(stream.url.absoluteString, hls: hls) != nil else { throw Failure.invalid }
            return stream
        }
        guard stream.url.path.hasPrefix("/tracks/"), stream.url.path.contains("/streams/") else {
            throw Failure.invalid
        }
        var value = try await token()
        for attempt in 0...1 {
            var request = URLRequest(url: stream.url, timeoutInterval: 10)
            request.setValue(SocialHTTP.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("OAuth " + value, forHTTPHeaderField: "Authorization")
            let (_, response) = try await SocialRedirects.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
            if http.statusCode == 401, attempt == 0 {
                value = try await token(rejected: value)
                continue
            }
            guard (300...399).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
            guard let url = Self.mediaURL(http.value(forHTTPHeaderField: "Location"), hls: hls) else {
                throw Self.unavailable
            }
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
            } catch Failure.status(let status) where [401, 403, 429].contains(status) {
                throw Failure.status(status)
            } catch {
                try Task.checkCancellation()
                last = error
            }
        }
        throw last
    }

    private struct Transcoding {
        let url: URL
        let hls: Bool
        let quality: String
        let priority: Int

        init?(_ row: Row) {
            guard row["snipped"] as? Bool != true,
                  let format = row["format"] as? Row,
                  let transport = SocialHTTP.text(format["protocol"])?.lowercased(),
                  ["progressive", "hls"].contains(transport),
                  let raw = SocialHTTP.text(row["url"]), let target = URL(string: raw),
                  SoundCloudPublicClient.permittedAPI(target),
                  target.path.contains("/media/") || target.path.contains("/stream/") else { return nil }
            let preset = SocialHTTP.text(row["preset"])?.lowercased() ?? ""
            let rawMime = SocialHTTP.text(format["mime_type"])?.lowercased() ?? ""
            let mime = rawMime.components(separatedBy: ";")[0].trimmed
            let aac = ["audio/mp4", "audio/aac", "audio/x-m4a"].contains(mime)
            let mp3 = mime == "audio/mpeg" || mime == "audio/mp3"
            let manifest = transport == "hls" && ["application/x-mpegurl", "application/vnd.apple.mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mime)
            let known = preset.hasPrefix("aac_") || preset.hasPrefix("mp3_") || preset.hasPrefix("abr_")
            guard aac || mp3 || manifest || (mime.isEmpty && known) else { return nil }
            let bitrate = [256, 160, 128, 96].first { preset.contains("_" + String($0)) }
            let codec = aac || preset.hasPrefix("aac_") ? "AAC" : (mp3 || preset.hasPrefix("mp3_") ? "MP3" : "")
            let hls = transport == "hls"
            let parts = [codec, bitrate.map { "\($0) Кбит/с" } ?? "", hls ? "HLS" : ""]
            self.url = target
            self.hls = hls
            self.quality = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            self.priority = (bitrate ?? 0) * 2 + (hls ? 0 : 1)
        }
    }

    func publicStream(_ link: URL?, expected: String) async throws -> Stream {
        let root: Row
        if let link {
            guard SocialHTTP.https(link.absoluteString, hosts: ["soundcloud.com"]) != nil else { throw Failure.invalid }
            root = try await get(.publicCatalog, "resolve", ["url": link.absoluteString])
        } else {
            guard let id = expected.split(separator: ":").last, UInt64(id) != nil else { throw Failure.invalid }
            let url = try endpoint(.publicCatalog, "tracks", ["ids": String(id)])
            let raw = try await request(url, mode: .publicCatalog)
            let rows = raw as? [Row] ?? (raw as? Row)?["collection"] as? [Row]
            guard let row = rows?.first else { throw Self.unavailable }
            root = row
        }
        let policy = SocialHTTP.text(root["policy"])?.uppercased() ?? "ALLOW"
        let access = SocialHTTP.text(root["access"])?.lowercased() ?? "playable"
        guard Self.urn(root, type: "tracks") == expected, root["kind"] as? String == "track",
              root["streamable"] as? Bool != false, root["sharing"] as? String != "private",
              policy == "ALLOW", access == "playable",
              let media = root["media"] as? Row, let rows = media["transcodings"] as? [Row]
        else { throw Self.unavailable }
        let candidates = rows.compactMap(Transcoding.init).sorted { $0.priority > $1.priority }
        var fields: [String: String] = [:]
        fields["track_authorization"] = SocialHTTP.text(root["track_authorization"])
        for candidate in candidates {
            try Task.checkCancellation()
            do {
                let target = try SocialHTTP.makeURL(candidate.url.absoluteString, fields)
                let response = try await publicResponse(target)
                let raw: String?
                switch response.status {
                case 200...299:
                    let result = try JSONSerialization.jsonObject(with: response.data) as? Row
                    raw = SocialHTTP.text(result?["url"])
                case 301, 302, 303, 307, 308: raw = response.location
                default: throw Failure.status(response.status)
                }
                if let url = Self.mediaURL(raw, hls: candidate.hls) {
                    return Stream(url: url, quality: candidate.quality)
                }
            } catch Failure.status(let code) where [401, 403, 429].contains(code) {
                throw Failure.status(code)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
            }
        }
        throw Self.unavailable
    }
}

/// A public web client identifier is separate from the user's account. Neither
/// the site nor the asset requests share cookies, credentials or redirects.
actor SoundCloudPublicClient {
    struct Response: Sendable {
        let status: Int
        let data: Data
        var location: String? = nil
    }
    typealias Fetch = @Sendable (URLRequest) async throws -> Response
    private typealias Failure = SocialHTTP.Failure
    private struct Cached: Codable {
        let identifier: String
        let replaced: String?
        let expires: Date
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static let shared = SoundCloudPublicClient(persistent: true)
    private static let storeKey = "soundcloud.public.identifier.v1"
    private static let missing = Failure.message("Не удалось обновить публичный каталог SoundCloud. Повторите позже или укажите свой Public Client ID.")
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 7
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private let fetch: Fetch
    private let persistent: Bool
    private var cached: Cached?
    private var resolving: Task<String, Error>?
    private var retryAfter = Date.distantPast

    init(persistent: Bool = false, fetch: Fetch? = nil) {
        self.persistent = persistent
        self.fetch = fetch ?? { request in
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
            return Response(status: http.statusCode, data: data, location: http.value(forHTTPHeaderField: "Location"))
        }
        if persistent, let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let stored = try? JSONDecoder().decode(Cached.self, from: data),
           Self.valid(stored.identifier), stored.expires > Date() {
            cached = stored
        }
    }

    static func valid(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    static func assets(_ html: String) -> [URL] {
        let pattern = #"<script\b[^>]*?\ssrc\s*=\s*['"]((?:https:)?//a-v2\.sndcdn\.com/assets/[A-Za-z0-9._-]+\.js(?:\?[A-Za-z0-9=&._~-]*)?)['"]"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let source = html as NSString
        var seen = Set<URL>()
        return regex.matches(in: html, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let path = source.substring(with: match.range(at: 1))
            guard let url = URL(string: path.hasPrefix("//") ? "https:" + path : path),
                  SocialHTTP.safeURL(url), url.host?.lowercased() == "a-v2.sndcdn.com",
                  url.path.hasPrefix("/assets/"), url.pathExtension == "js",
                  !SocialHTTP.hasCredentials(url), seen.insert(url).inserted else { return nil }
            return url
        }
    }

    static func publicID(in script: String) -> String? {
        let pattern = #"\bclient_id["']?\s*:\s*["']([a-zA-Z0-9]{32})["']"#
        let text = script as NSString
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: script, range: NSRange(location: 0, length: text.length))
        else { return nil }
        return text.substring(with: match.range(at: 1))
    }

    private static func makeRequest(_ url: URL, accepting: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 7)
        request.httpShouldHandleCookies = false
        // The mobile HTML shell uses different scripts and a different host.
        // Ask for the same public web catalogue on all devices.
        request.setValue("RXPlaya-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue(accepting, forHTTPHeaderField: "Accept")
        return request
    }

    private static func discover(_ fetch: @escaping Fetch) async throws -> String {
        let homepage = try SocialHTTP.makeURL("https://soundcloud.com/")
        let response = try await fetch(makeRequest(homepage, accepting: "text/html"))
        guard response.status == 200, response.data.count <= 4_000_000 else { throw missing }
        let urls = Array(assets(String(decoding: response.data, as: UTF8.self)).reversed())
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        // Inspect only referenced application bundles, starting at the end of
        // the document. At most two downloads may be in flight.
        for start in stride(from: 0, to: urls.count, by: 2) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { break }
            let found = await withTaskGroup(of: String?.self, returning: String?.self) { tasks in
                for url in urls[start..<min(urls.count, start + 2)] {
                    tasks.addTask {
                        guard !Task.isCancelled,
                              let page = try? await fetch(makeRequest(url, accepting: "application/javascript, */*;q=0.5")),
                              page.status == 200, page.data.count <= 8_000_000, !Task.isCancelled else { return nil }
                        return publicID(in: String(decoding: page.data, as: UTF8.self))
                    }
                }
                for await result in tasks {
                    if let result { tasks.cancelAll(); return result }
                }
                return nil
            }
            if let found { return found }
        }
        throw missing
    }

    func identifier(configured: String?, replacing rejected: String? = nil) async throws -> String {
        let manual = configured.flatMap { Self.valid($0) ? $0 : nil }
        if let resolving { return try await resolving.value }
        let now = Date()
        if let manual, cached?.replaced != manual, manual != rejected { return manual }
        if let cached, cached.expires > now, cached.identifier != rejected { return cached.identifier }
        guard now >= retryAfter else { throw Self.missing }
        let job = Task<String, Error> {
            defer { resolving = nil }
            do {
                let fresh = try await Self.discover(fetch)
                let value = Cached(identifier: fresh, replaced: manual, expires: Date().addingTimeInterval(12 * 3600))
                cached = value
                if persistent, let data = try? JSONEncoder().encode(value) {
                    UserDefaults.standard.set(data, forKey: Self.storeKey)
                }
                if fresh == rejected { retryAfter = Date().addingTimeInterval(60) }
                return fresh
            } catch {
                retryAfter = Date().addingTimeInterval(30)
                throw error
            }
        }
        resolving = job
        return try await job.value
    }

    static func permittedAPI(_ url: URL) -> Bool {
        guard SocialHTTP.safeURL(url), !SocialHTTP.hasCredentials(url), let host = url.host?.lowercased() else {
            return false
        }
        return host == "api-v2.soundcloud.com" || host == "api-media.soundcloud.com" ||
            host.hasSuffix(".api-media.soundcloud.com")
    }

    /// A generic 401 or 403 on a catalogue endpoint may indicate a rotated
    /// public identifier. Media restrictions and explicit denials are final.
    private static func canRefresh(_ response: Response, url: URL) -> Bool {
        guard url.host?.lowercased() == "api-v2.soundcloud.com",
              response.status == 401 || response.status == 403 else { return false }
        let message = String(decoding: response.data.prefix(4096), as: UTF8.self).lowercased()
        if ["blocked", "restricted", "not available", "not permitted", "denied", "copyright",
            "subscription", "private", "geo_block", "rate limit"].contains(where: { message.contains($0) }) {
            return false
        }
        if message.contains("client_id") || message.contains("invalid_client") { return true }
        return url.path == "/resolve" || url.path == "/tracks" ||
            url.path.hasPrefix("/search/") || url.path.hasPrefix("/users/")
    }

    func response(for url: URL, configured: String?) async throws -> Response {
        guard Self.permittedAPI(url) else { throw Failure.invalid }
        try Task.checkCancellation()
        var client = try await identifier(configured: configured)
        for attempt in 0...1 {
            try Task.checkCancellation()
            let target = try SocialHTTP.makeURL(url.absoluteString, ["client_id": client])
            let response = try await fetch(Self.makeRequest(target, accepting: "application/json"))
            try Task.checkCancellation()
            if attempt == 0, Self.canRefresh(response, url: url) {
                let fresh = try await identifier(configured: configured, replacing: client)
                guard fresh != client else { throw Failure.status(response.status) }
                client = fresh
                continue
            }
            return response
        }
        throw Failure.invalid
    }
}
