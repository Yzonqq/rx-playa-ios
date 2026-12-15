import Foundation
import CryptoKit

/// Read-only OAuth API access. Imported playlist entries retain their original
/// links. Media URLs and credentials never leave their issuing provider.
enum LinkedService: String, CaseIterable, Identifiable, Sendable {
    case spotify, google

    var id: String { rawValue }
    var name: String { self == .spotify ? "Spotify" : "Google" }
    var libraryName: String { self == .spotify ? "Spotify" : "YouTube" }
    var setting: String { self == .spotify ? "SpotifyClientID" : "GoogleIOSClientID" }
    var key: String { "oauth." + rawValue + ".session" }
    var clientID: String {
        if let value = SocialHTTP.text(UserDefaults.standard.string(forKey: "client." + setting)) { return value }
        return SocialHTTP.config(setting) ?? ""
    }

    var tokenURL: String {
        self == .spotify ? "https://accounts.spotify.com/api/token" : "https://oauth2.googleapis.com/token"
    }
    var profileURL: String {
        self == .spotify ? "https://api.spotify.com/v1/me" : "https://openidconnect.googleapis.com/v1/userinfo"
    }

    func redirect(for client: String) throws -> String {
        if self == .spotify {
            guard client.range(of: #"^[a-zA-Z0-9]{16,128}$"#, options: .regularExpression) != nil else {
                throw RXError.message("Укажите Client ID из Spotify for Developers.")
            }
            return "rxplaya-spotify://callback"
        }
        let suffix = ".apps.googleusercontent.com"
        guard client.hasSuffix(suffix),
              client.range(of: #"^[a-zA-Z0-9-]+\.apps\.googleusercontent\.com$"#, options: .regularExpression) != nil
        else { throw RXError.message("Нужен идентификатор клиента Google для iOS из Google Cloud.") }
        return "com.googleusercontent.apps.\(client.dropLast(suffix.count)):/oauth2redirect"
    }
}

struct NativeLogin: Sendable {
    let service: LinkedService
    let clientID: String
    let state: String
    let verifier: String
    let redirect: String
    let url: URL

    init(_ service: LinkedService, clientID: String) throws {
        self.service = service
        self.clientID = clientID.trimmed
        redirect = try service.redirect(for: self.clientID)
        state = UUID().uuidString
        verifier = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var parameters = [
            "client_id": self.clientID, "redirect_uri": redirect, "response_type": "code",
            "state": state, "code_challenge": challenge, "code_challenge_method": "S256"
        ]
        let endpoint: String
        switch service {
        case .spotify:
            endpoint = "https://accounts.spotify.com/authorize"
            parameters["scope"] = "user-read-private user-library-read playlist-read-private"
        case .google:
            endpoint = "https://accounts.google.com/o/oauth2/v2/auth"
            parameters["access_type"] = "offline"
            parameters["prompt"] = "select_account consent"
            parameters["scope"] = "openid profile https://www.googleapis.com/auth/youtube.readonly"
        }
        url = try SocialHTTP.makeURL(endpoint, parameters)
    }

    func authorizationCode(from url: URL) throws -> String {
        let invalid = RXError.message("Сеанс входа не совпал. Начните вход заново.")
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.fragment == nil, let items = parts.queryItems else { throw invalid }
        parts.query = nil
        let states = items.filter { $0.name == "state" }
        guard parts.string == redirect, states.count == 1, states.first?.value == state else { throw invalid }
        if items.contains(where: { $0.name == "error" }) {
            throw RXError.message("\(service.name) не предоставил доступ к аккаунту.")
        }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, (1...8192).contains(code.utf8.count),
              code.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
        return code
    }
}

struct LinkedProfile: Codable, Equatable, Sendable {
    let id: String
    let displayName: String
    let picture: URL?
}

struct LinkedEntry: Identifiable, Sendable {
    let key: String
    let title: String
    let subtitle: String
    let link: URL
    var playback: Track? = nil
    var id: String { key }
}

enum LinkedCollection: Equatable, Sendable {
    case playlists
    case likes
    case playlist(String)
}

struct LinkedPage: Sendable {
    let items: [LinkedEntry]
    let next: String?
}

actor AccountIntegration {
    typealias Row = [String: Any]
    static let shared = AccountIntegration()
    private struct Session: Codable, Sendable {
        let client: String
        let access: String
        let refresh: String?
        let expires: Date
        var profile: LinkedProfile?
    }
    private var refreshing = [LinkedService: Task<Session, Error>]()
    private var generations = [LinkedService: UUID]()

    private static func stored(_ service: LinkedService) -> Session? {
        guard let raw = Keychain.read(service.key) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: Data(raw.utf8))
    }

    static func profile(_ service: LinkedService) -> LinkedProfile? {
        stored(service)?.profile
    }

    private func persist(_ session: Session, service: LinkedService) throws {
        let raw = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        try Keychain.write(raw, for: service.key)
    }

    private static func issue(_ service: LinkedService, client: String, fields: [String: String],
                              previous: Session? = nil) async throws -> Session {
        var parameters = fields
        parameters["client_id"] = client
        let form = try SocialHTTP.makeURL(service.tokenURL, parameters)
        guard let body = URLComponents(url: form, resolvingAgainstBaseURL: false)?.percentEncodedQuery else {
            throw SocialHTTP.Failure.invalid
        }
        var request = URLRequest(url: try SocialHTTP.makeURL(service.tokenURL))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        do {
            let response = try await SocialHTTP.json(request) as? Row
            guard let access = SocialHTTP.text(response?["access_token"]),
                  access.rangeOfCharacter(from: .controlCharacters) == nil,
                  let expires = response?["expires_in"] as? NSNumber, expires.doubleValue > 0 else {
                throw SocialHTTP.Failure.invalid
            }
            return Session(client: client, access: access,
                           refresh: SocialHTTP.text(response?["refresh_token"]) ?? previous?.refresh,
                           expires: Date().addingTimeInterval(expires.doubleValue), profile: previous?.profile)
        } catch SocialHTTP.Failure.status(let code) where code == 400 || code == 401 {
            throw RXError.message("\(service.name) отклонил запрос. Проверьте Client ID и адрес возврата, затем войдите снова.")
        }
    }

    private static func read(_ url: URL, access: String) async throws -> sending Row {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + access, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let row = try await SocialHTTP.json(request) as? Row else { throw SocialHTTP.Failure.invalid }
        return row
    }

    static func parseProfile(_ row: Row, service: LinkedService) throws -> LinkedProfile {
        let identifier = service == .spotify
            ? (SocialHTTP.text(row["account_id"]) ?? SocialHTTP.text(row["id"]))
            : SocialHTTP.text(row["sub"])
        guard let id = identifier else { throw SocialHTTP.Failure.invalid }
        let name = SocialHTTP.text(row[service == .spotify ? "display_name" : "name"]) ?? service.name
        let images = row["images"] as? [Row]
        let image = service == .spotify
            ? SocialHTTP.https(images?.first?["url"], hosts: ["scdn.co", "spotifycdn.com", "spotify.com"])
            : SocialHTTP.https(row["picture"], hosts: ["googleusercontent.com"])
        return LinkedProfile(id: id, displayName: name, picture: image)
    }

    func complete(_ login: NativeLogin, callback: URL) async throws -> LinkedProfile {
        let code = try login.authorizationCode(from: callback)
        let service = login.service
        let ticket = UUID()
        generations[service] = ticket
        refreshing.removeValue(forKey: service)?.cancel()
        var session = try await Self.issue(service, client: login.clientID, fields: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": login.redirect,
            "code_verifier": login.verifier
        ])
        let row = try await Self.read(SocialHTTP.makeURL(service.profileURL), access: session.access)
        let profile = try Self.parseProfile(row, service: service)
        try Task.checkCancellation()
        guard generations[service] == ticket else { throw CancellationError() }
        session.profile = profile
        try persist(session, service: service)
        return profile
    }

    private func credentials(_ service: LinkedService, rejected: String? = nil) async throws -> Session {
        let expired = RXError.message("Войдите в \(service.name) снова.")
        guard let session = Self.stored(service) else { throw expired }
        if let rejected, rejected != session.access { return session }
        if rejected == nil && session.expires.timeIntervalSinceNow > 60 { return session }
        if let pending = refreshing[service] { return try await pending.value }
        guard let refresh = session.refresh else { throw expired }
        let generation = generations[service]
        let task = Task<Session, Error> {
            defer { if self.generations[service] == generation { self.refreshing[service] = nil } }
            let next = try await Self.issue(service, client: session.client, fields: [
                "grant_type": "refresh_token", "refresh_token": refresh
            ], previous: session)
            guard self.generations[service] == generation else { throw CancellationError() }
            try self.persist(next, service: service)
            return next
        }
        refreshing[service] = task
        return try await task.value
    }

    private func get(_ url: URL, service: LinkedService) async throws -> Row {
        let generation = generations[service]
        let session = try await credentials(service)
        try Task.checkCancellation()
        do {
            let result: Row
            do {
                result = try await Self.read(url, access: session.access)
            } catch SocialHTTP.Failure.status(401) {
                guard generations[service] == generation else { throw CancellationError() }
                let refreshed = try await credentials(service, rejected: session.access)
                result = try await Self.read(url, access: refreshed.access)
            }
            try Task.checkCancellation()
            guard generations[service] == generation else { throw CancellationError() }
            return result
        } catch SocialHTTP.Failure.status(403) {
            if service == .google {
                throw RXError.message("Нет доступа к YouTube. Включите YouTube Data API v3 и разрешите просмотр библиотеки при входе.")
            }
            throw RXError.message("Spotify не разрешил доступ. Проверьте права приложения и доступность плейлиста.")
        } catch SocialHTTP.Failure.status(429) {
            throw RXError.message("Слишком много запросов. Повторите позже.")
        }
    }

    func refreshProfile(_ service: LinkedService) async throws -> LinkedProfile {
        let row = try await get(SocialHTTP.makeURL(service.profileURL), service: service)
        let profile = try Self.parseProfile(row, service: service)
        guard var session = Self.stored(service) else { throw CancellationError() }
        session.profile = profile
        try persist(session, service: service)
        return profile
    }

    func logout(_ service: LinkedService) throws {
        generations[service] = UUID()
        refreshing.removeValue(forKey: service)?.cancel()
        try Keychain.write(nil, for: service.key)
    }

    // Only cursors cross the network boundary. Pagination rebuilds the next URL
    // using the original host and path, never a URL supplied by a playlist.
    static func requestURL(_ service: LinkedService, collection: LinkedCollection, cursor: String?) throws -> URL {
        if case .playlist(let id) = collection {
            guard id.range(of: #"^[a-zA-Z0-9_-]{1,160}$"#, options: .regularExpression) != nil else {
                throw SocialHTTP.Failure.invalid
            }
        }
        var fields: [String: String]
        let path: String
        switch service {
        case .spotify:
            fields = ["limit": "50"]
            if let cursor {
                guard let offset = UInt(cursor) else { throw SocialHTTP.Failure.invalid }
                fields["offset"] = String(offset)
            }
            switch collection {
            case .playlists: path = "me/playlists"
            case .likes: path = "me/tracks"
            case .playlist(let id): path = "playlists/\(id)/items"
            }
            return try SocialHTTP.makeURL("https://api.spotify.com/v1/" + path, fields)
        case .google:
            fields = ["part": "snippet", "maxResults": "50"]
            fields["pageToken"] = cursor
            switch collection {
            case .playlists: path = "playlists"; fields["mine"] = "true"
            case .likes: path = "videos"; fields["myRating"] = "like"
            case .playlist(let id): path = "playlistItems"; fields["playlistId"] = id
            }
            return try SocialHTTP.makeURL("https://www.googleapis.com/youtube/v3/" + path, fields)
        }
    }

    static func parseEntry(_ raw: Row, service: LinkedService, collection: LinkedCollection) -> LinkedEntry? {
        switch service {
        case .spotify:
            let row = (raw["item"] as? Row) ?? (raw["track"] as? Row) ?? raw
            guard let id = SocialHTTP.text(row["id"]), let title = SocialHTTP.text(row["name"]),
                  id.range(of: #"^[A-Za-z0-9]+$"#, options: .regularExpression) != nil else { return nil }
            let owner = row["owner"] as? Row
            let artists = (row["artists"] as? [Row])?.compactMap { SocialHTTP.text($0["name"]) }
            let subtitle = SocialHTTP.text(owner?["display_name"]) ?? artists?.joined(separator: ", ") ?? ""
            let type = collection == .playlists ? "playlist" : (row["type"] as? String == "episode" ? "episode" : "track")
            guard let link = URL(string: "https://open.spotify.com/\(type)/\(id)") else { return nil }
            return LinkedEntry(key: id, title: title, subtitle: subtitle, link: link)
        case .google:
            guard let row = raw["snippet"] as? Row, let title = SocialHTTP.text(row["title"]) else { return nil }
            let resource = row["resourceId"] as? Row
            guard let id = SocialHTTP.text(resource?["videoId"]) ?? SocialHTTP.text(raw["id"]),
                  id.range(of: #"^[a-zA-Z0-9_-]{1,160}$"#, options: .regularExpression) != nil else { return nil }
            let path = collection == .playlists ? "playlist?list=" : "watch?v="
            guard let link = URL(string: "https://www.youtube.com/" + path + id) else { return nil }
            let subtitle = SocialHTTP.text(row["videoOwnerChannelTitle"]) ?? SocialHTTP.text(row["channelTitle"]) ?? ""
            return LinkedEntry(key: id, title: title, subtitle: subtitle, link: link)
        }
    }

    func page(_ service: LinkedService, collection: LinkedCollection, cursor: String?) async throws -> LinkedPage {
        let url = try Self.requestURL(service, collection: collection, cursor: cursor)
        let row = try await get(url, service: service)
        guard let items = row["items"] as? [Any] else { throw SocialHTTP.Failure.invalid }
        var next: String?
        if service == .google {
            next = SocialHTTP.text(row["nextPageToken"])
        } else if let raw = SocialHTTP.text(row["next"]), let parts = URLComponents(string: raw),
                  parts.scheme == "https", parts.host == "api.spotify.com", parts.path == url.path {
            next = parts.queryItems?.first(where: { $0.name == "offset" })?.value
        }
        var values = items.compactMap { $0 as? Row }.compactMap { raw -> LinkedEntry? in
            guard var entry = Self.parseEntry(raw, service: service, collection: collection) else { return nil }
            if service == .spotify && collection != .playlists { entry.playback = Self.spotifyTrack(raw) }
            return entry
        }
        if service == .google && collection != .playlists {
            let videoRows = try await videoTracks(values)
            for (index, track) in videoRows.enumerated() { values[index].playback = track }
        }
        try Task.checkCancellation()
        return LinkedPage(items: values, next: next)
    }
}

extension AccountIntegration {
    static let spotifyChartID = "37i9dQZEVXbMDoHDwVN2tF"

    static func spotifyPlaylistID(_ input: String) throws -> String {
        let invalid = RXError.message("Вставьте прямую ссылку на плейлист с open.spotify.com.")
        guard let url = URL(string: input.trimmed), SocialHTTP.safeURL(url),
              url.host?.lowercased() == "open.spotify.com" else { throw invalid }
        var parts = url.path.split(separator: "/").map { String($0) }
        if parts.first?.hasPrefix("intl-") == true { parts.removeFirst() }
        guard parts.count == 2, parts[0] == "playlist",
              parts[1].range(of: #"^[a-zA-Z0-9]{1,160}$"#, options: .regularExpression) != nil else { throw invalid }
        return parts[1]
    }

    func spotifyPlaylist(_ input: String) async throws -> (title: String, tracks: [Track]) {
        let id = try Self.spotifyPlaylistID(input)
        let url = try SocialHTTP.makeURL("https://api.spotify.com/v1/playlists/" + id, ["fields": "id,name"])
        let info = try await get(url, service: .spotify)
        guard SocialHTTP.text(info["id"]) == id, let name = SocialHTTP.text(info["name"]) else {
            throw SocialHTTP.Failure.invalid
        }
        let tracks = try await spotifyTracks(.playlist(id))
        return (name, tracks)
    }

    static func spotifyTrack(_ raw: Row) -> Track? {
        let row = (raw["item"] as? Row) ?? (raw["track"] as? Row) ?? raw
        guard (row["type"] as? String ?? "track") == "track", row["is_local"] as? Bool != true,
              let entry = parseEntry(row, service: .spotify, collection: .likes),
              !entry.subtitle.isEmpty else { return nil }
        let album = row["album"] as? Row
        let image = (album?["images"] as? [Row])?.first
        let external = row["external_ids"] as? Row
        return Track(source: .spotify, key: entry.key, title: entry.title, artist: entry.subtitle,
                     album: SocialHTTP.text(album?["name"]) ?? "",
                     duration: SocialHTTP.seconds(row["duration_ms"]) / 1000,
                     artwork: SocialHTTP.https(image?["url"], hosts: ["scdn.co", "spotifycdn.com"]),
                     permalink: entry.link, isrc: SocialHTTP.text(external?["isrc"]))
    }

    static func spotifyOffset(_ row: Row, url: URL, previous: Int) throws -> String? {
        guard let next = SocialHTTP.text(row["next"]) else { return nil }
        guard let parts = URLComponents(string: next), parts.scheme == "https",
              parts.host == "api.spotify.com", parts.path == url.path,
              let value = parts.queryItems?.first(where: { $0.name == "offset" })?.value,
              let offset = Int(value), offset > previous else {
            throw RXError.message("Spotify вернул неверное продолжение списка.")
        }
        return String(offset)
    }

    func entries(_ service: LinkedService, collection: LinkedCollection) async throws -> [LinkedEntry] {
        let session = generations[service]
        var cursor: String?
        var visited = Set<String>()
        var items = [LinkedEntry]()
        repeat {
            try Task.checkCancellation()
            guard generations[service] == session else { throw CancellationError() }
            let response = try await page(service, collection: collection, cursor: cursor)
            items += response.items
            cursor = response.next
            if let cursor, !visited.insert(cursor).inserted { throw SocialHTTP.Failure.invalid }
        } while cursor != nil
        return items
    }

    /// The first page is the seed pool. Full library imports use spotifyTracks instead.
    func spotifySeeds() async throws -> [Track] {
        let url = try Self.requestURL(.spotify, collection: .likes, cursor: nil)
        let result = try await get(url, service: .spotify)
        return (result["items"] as? [Row] ?? []).compactMap(Self.spotifyTrack)
    }

    func spotifyTracks(_ collection: LinkedCollection) async throws -> [Track] {
        guard collection != .playlists else { throw SocialHTTP.Failure.invalid }
        var cursor: String?
        var tracks = [Track]()
        let owner = generations[.spotify]
        repeat {
            try Task.checkCancellation()
            guard generations[.spotify] == owner else { throw CancellationError() }
            let url = try Self.requestURL(.spotify, collection: collection, cursor: cursor)
            let row = try await get(url, service: .spotify)
            guard let items = row["items"] as? [Any] else { throw SocialHTTP.Failure.invalid }
            tracks += items.compactMap { $0 as? Row }.compactMap(Self.spotifyTrack)
            cursor = try Self.spotifyOffset(row, url: url, previous: Int(cursor ?? "") ?? 0)
        } while cursor != nil
        guard !tracks.isEmpty else { throw RXError.message("В этом списке Spotify нет доступных треков.") }
        return tracks
    }

    func spotifySearch(_ query: String, kind: SearchCategory, offset: Int) async throws -> SearchBatch {
        guard (0...990).contains(offset) else { return SearchBatch() }
        let type = kind.rawValue
        let url = try SocialHTTP.makeURL("https://api.spotify.com/v1/search", [
            "q": query, "type": type, "offset": String(offset), "limit": "10"
        ])
        let result = try await get(url, service: .spotify)
        guard let page = result[type + "s"] as? Row,
              let values = page["items"] as? [Any] else { throw SocialHTTP.Failure.invalid }
        let rows = values.compactMap { $0 as? Row }
        let next = try Self.spotifyOffset(page, url: url, previous: offset).flatMap { (Int($0) ?? 1000) <= 990 ? $0 : nil }
        if kind == .track { return SearchBatch(items: rows.compactMap(Self.spotifyTrack), next: next) }
        let entities = rows.compactMap { row -> SearchEntity? in
            guard let entry = Self.parseEntry(row, service: .spotify, collection: .likes),
                  let link = URL(string: "https://open.spotify.com/\(type)/\(entry.key)") else { return nil }
            let image = (row["images"] as? [Row])?.first
            let cover = SocialHTTP.https(image?["url"], hosts: ["scdn.co", "spotifycdn.com"])
            return SearchEntity(source: .spotify, name: entry.title, subtitle: entry.subtitle, link: link, artwork: cover)
        }
        return SearchBatch(entities: entities, next: next)
    }

    private func youtube(_ resource: String, _ fields: [String: String]) async throws -> Row {
        let url = try SocialHTTP.makeURL("https://www.googleapis.com/youtube/v3/" + resource, fields)
        if Self.stored(.google) != nil {
            do { return try await get(url, service: .google) }
            catch {
                try Task.checkCancellation()
                guard SocialHTTP.config("YouTubeAPIKey") != nil else { throw error }
            }
        }
        guard let key = SocialHTTP.config("YouTubeAPIKey") else {
            throw RXError.message("Войдите через Google для поиска видео.")
        }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        request.setValue(Bundle.main.bundleIdentifier, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
        guard let response = try await SocialHTTP.json(request) as? Row else { throw SocialHTTP.Failure.invalid }
        return response
    }

    // Playlist items have no duration, so enrich them before storing the
    // tracks. Missing details must not prevent a visible video from opening.
    func videoTracks(_ entries: [LinkedEntry]) async throws -> [Track] {
        let session = generations[.google]
        var lengths = [String: Double]()
        for start in stride(from: 0, to: entries.count, by: 50) {
            try Task.checkCancellation()
            guard generations[.google] == session else { throw CancellationError() }
            let ids = entries[start..<min(start + 50, entries.count)].map(\.key)
            do {
                let batch = try await CatalogDeadline.run(5) { try await self.durations(for: ids) }
                lengths.merge(batch) { first, _ in first }
            } catch { try Task.checkCancellation(); break }
        }
        try Task.checkCancellation()
        guard generations[.google] == session else { throw CancellationError() }
        return entries.map {
            Track(source: .youtube, key: $0.key, title: $0.title, artist: $0.subtitle,
                  duration: lengths[$0.key] ?? 0, permalink: $0.link)
        }
    }

    private func durations(for ids: [String]) async throws -> [String: Double] {
        guard !ids.isEmpty else { return [:] }
        let detail = try await youtube("videos", ["part": "contentDetails", "id": ids.joined(separator: ",")])
        var result = [String: Double]()
        for item in detail["items"] as? [Row] ?? [] {
            guard let id = SocialHTTP.text(item["id"]), let content = item["contentDetails"] as? Row,
                  let duration = SocialHTTP.text(content["duration"]) else { continue }
            result[id] = Self.videoSeconds(duration)
        }
        return result
    }

    static func videoSeconds(_ raw: String) -> Double {
        let pattern = #"^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#
        let text = raw as NSString
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: raw, range: NSRange(location: 0, length: text.length))
        else { return 0 }
        func value(_ index: Int) -> Double {
            let range = match.range(at: index)
            return range.location == NSNotFound ? 0 : SocialHTTP.seconds(text.substring(with: range))
        }
        return ((value(1) * 24 + value(2)) * 60 + value(3)) * 60 + value(4)
    }

    static func youtubeTrack(_ row: Row, seconds: Double) -> Track? {
        guard let id = (row["id"] as? Row)?["videoId"] as? String,
              id.range(of: #"^[a-zA-Z0-9_-]{1,160}$"#, options: .regularExpression) != nil,
              let snippet = row["snippet"] as? Row, let rawTitle = SocialHTTP.text(snippet["title"]),
              let link = URL(string: "https://www.youtube.com/watch?v=" + id) else { return nil }
        func decoded(_ value: String) -> String {
            value.replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
        }
        let thumbnails = snippet["thumbnails"] as? Row
        let images = ["high", "medium", "default"].compactMap { thumbnails?[$0] as? Row }
        let channel = decoded(SocialHTTP.text(snippet["channelTitle"]) ?? "YouTube")
        return Track(source: .youtube, key: id, title: decoded(rawTitle),
                     artist: channel.hasSuffix(" - Topic") ? String(channel.dropLast(8)) : channel,
                     duration: seconds,
                     artwork: SocialHTTP.https(images.first?["url"], hosts: ["ytimg.com"]), permalink: link)
    }

    func youtubePlaylists(_ query: String, cursor: String?) async throws -> SearchBatch {
        var fields = ["q": query + " music", "type": "playlist", "part": "snippet", "maxResults": "50"]
        fields["pageToken"] = cursor
        let result = try await youtube("search", fields)
        guard let rows = result["items"] as? [Row] else { throw SocialHTTP.Failure.invalid }
        let links = rows.compactMap { row -> SearchEntity? in
            guard let id = (row["id"] as? Row)?["playlistId"] as? String,
                  id.range(of: #"^[a-zA-Z0-9_-]{1,160}$"#, options: .regularExpression) != nil,
                  let link = URL(string: "https://www.youtube.com/playlist?list=" + id),
                  let snippet = row["snippet"] as? Row, let title = SocialHTTP.text(snippet["title"]) else { return nil }
            let thumbnails = snippet["thumbnails"] as? Row
            let image = thumbnails?["medium"] as? Row
            let cover = SocialHTTP.https(image?["url"], hosts: ["ytimg.com"])
            return SearchEntity(source: .youtube, name: title,
                                subtitle: SocialHTTP.text(snippet["channelTitle"]) ?? "", link: link, artwork: cover)
        }
        return SearchBatch(entities: links, next: SocialHTTP.text(result["nextPageToken"]))
    }

    func youtubeSearch(_ query: String, cursor: String?) async throws -> SearchBatch {
        if Self.stored(.google) != nil || SocialHTTP.config("YouTubeAPIKey") != nil {
            do {
                let batch = try await CatalogDeadline.run(4) {
                    try await self.youtubeDataSearch(query, cursor: cursor)
                }
                if cursor != nil || batch.items.contains(where: { $0.duration > 0 }) { return batch }
                // Preserve clickable videos even when the duration request failed.
                let extra = try? await PublicCatalog.youtube(query)
                try Task.checkCancellation()
                if let extra, !extra.items.isEmpty { return extra }
                return batch
            } catch {
                try Task.checkCancellation()
                if cursor != nil { throw error }
            }
        }
        return try await PublicCatalog.youtube(query)
    }

    private func youtubeDataSearch(_ query: String, cursor: String?) async throws -> SearchBatch {
        var fields = ["q": query, "type": "video", "videoCategoryId": "10", "videoEmbeddable": "true", "part": "snippet", "maxResults": "50"]
        fields["pageToken"] = cursor
        let response = try await youtube("search", fields)
        guard let rows = response["items"] as? [Row] else { throw SocialHTTP.Failure.invalid }
        let ids = rows.compactMap { ($0["id"] as? Row)?["videoId"] as? String }
        let durations = (try? await durations(for: ids)) ?? [:]
        try Task.checkCancellation()
        let tracks = rows.compactMap { row -> Track? in
            let key = (row["id"] as? Row)?["videoId"] as? String ?? ""
            return Self.youtubeTrack(row, seconds: durations[key] ?? 0)
        }
        return SearchBatch(items: tracks, next: SocialHTTP.text(response["nextPageToken"]))
    }
}
