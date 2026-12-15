import Foundation
import CryptoKit

/// Keep OAuth headers and form bodies on their issuing host, including on 307/308.
final class SocialRedirects: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: SocialRedirects(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let origin = task.originalRequest?.url?.host,
              let target = request.url, SocialHTTP.safeURL(target),
              target.host == origin, request.httpMethod == "GET" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum SocialHTTP {
    typealias Row = [String: Any]

    enum Failure: LocalizedError {
        case status(Int), message(String), invalid
        var errorDescription: String? {
            switch self {
            case .status(let status): return "Музыкальный сервис вернул HTTP \(status)."
            case .message(let text): return text
            case .invalid: return "Сервис вернул неожиданные данные."
            }
        }
    }

    /// Identify our own client consistently on the API and media requests.
    static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let safeVersion = version.filter { $0.isASCII && ($0.isNumber || $0 == ".") }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "RXPlaya/\(safeVersion.isEmpty ? "1.0" : safeVersion) (iPhone; iOS \(os.majorVersion).\(os.minorVersion); AVFoundation)"
    }()

    /// Signed media URLs stay byte-for-byte intact. Never pass account or
    /// API credentials as part of a URL to AVFoundation or a redirect target.
    static func hasCredentials(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return true }
        let privateFields = ["access_token", "oauth_token", "refresh_token", "client_secret",
                             "authorization", "cookie", "password"]
        return parts.fragment != nil || (parts.queryItems ?? []).contains { privateFields.contains($0.name.lowercased()) }
    }

    static func config(_ key: String) -> String? {
        if ["VKAudioClientID", "SoundCloudPublicClientID"].contains(key),
           let value = text(UserDefaults.standard.string(forKey: "client." + key)) { return value }
        guard let string = text(Bundle.main.object(forInfoDictionaryKey: key)), !string.hasPrefix("$(") else {
            return nil
        }
        return string
    }

    static func text(_ value: Any?) -> String? {
        let string = ((value as? String) ?? (value as? NSNumber)?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let string, !string.isEmpty, string != "null" else { return nil }
        return string
    }

    static func seconds(_ value: Any?) -> Double {
        guard let raw = text(value), let result = Double(raw), result.isFinite, result > 0 else { return 0 }
        return result
    }

    static func bpm(_ raw: Any?) -> Double? {
        let value = seconds(raw)
        return value > 0 ? value : nil
    }

    static func safeURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host != nil && url.user == nil &&
            url.password == nil && (url.port ?? 443) == 443
    }

    static func https(_ value: Any?, hosts: [String]) -> URL? {
        guard let raw = text(value), let url = URL(string: raw), safeURL(url),
              let host = url.host?.lowercased(),
              hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return url
    }

    static func makeURL(_ base: String, _ query: [String: String] = [:]) throws -> URL {
        guard var parts = URLComponents(string: base) else { throw Failure.invalid }
        if !query.isEmpty {
            var items = (parts.queryItems ?? []).filter { query[$0.name] == nil }
            items += query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.queryItems = items
            let escaped = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            parts.percentEncodedQuery = escaped
        }
        guard let url = parts.url, safeURL(url) else { throw Failure.invalid }
        return url
    }

    static func json(_ request: URLRequest) async throws -> sending Any {
        let (data, response) = try await SocialRedirects.session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.invalid }
        guard (200...299).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        if data.isEmpty { return Row() }
        return try JSONSerialization.jsonObject(with: data)
    }
}

/// Only IDs and metadata persist. A signed stream URL is resolved anew for each play.
actor VK {
    private typealias Row = SocialHTTP.Row
    private typealias Failure = SocialHTTP.Failure
    private static let hosts = [
        "vk.com", "vk.ru", "vkuseraudio.net", "vkuseraudio.com", "vkuseraudio.ru",
        "vkuser.net", "userapi.com", "vk-cdn.net", "vk-cdn.com", "vkuservideo.net"
    ]

    static func loginURL(state: String) throws -> URL {
        guard let id = SocialHTTP.config("VKAudioClientID"), !state.isEmpty else {
            throw Failure.message("Для входа ВК нужен VKAudioClientID приложения с доступом к аудио.")
        }
        return try SocialHTTP.makeURL("https://oauth.vk.com/authorize", [
            "client_id": id, "scope": "audio,offline", "response_type": "token",
            "display": "touch", "redirect_uri": "https://oauth.vk.com/blank.html",
            "revoke": "1", "state": state
        ])
    }

    static func apiRequest(_ method: String, fields: [String: String], token: String) throws -> URLRequest {
        guard !token.isEmpty, method.range(of: #"^[a-zA-Z]+\.[a-zA-Z]+$"#, options: .regularExpression) != nil
        else { throw Failure.invalid }
        var body = fields
        body["access_token"] = token
        body["v"] = "5.199"
        let endpoint = "https://api.vk.com/method/" + method
        var request = URLRequest(url: try SocialHTTP.makeURL(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue(SocialHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ru-RU,ru;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = try SocialHTTP.makeURL(endpoint, body)
        guard let query = URLComponents(url: form, resolvingAgainstBaseURL: false)?.percentEncodedQuery
        else { throw Failure.invalid }
        request.httpBody = Data(query.utf8)
        return request
    }

    private func request(_ method: String, _ fields: [String: String] = [:]) async throws -> Any {
        guard let token = Keychain.read("vk"), !token.isEmpty else {
            throw Failure.message("Войдите в аккаунт ВК.")
        }
        let request = try Self.apiRequest(method, fields: fields, token: token)
        let root = try await SocialHTTP.json(request) as? Row
        if let error = root?["error"] as? Row {
            switch SocialHTTP.text(error["error_code"]) {
            case "5": throw Failure.message("Сеанс ВК истёк. Войдите ещё раз.")
            case "7", "15", "201", "21":
                throw Failure.message("ВК не предоставил этому приложению доступ к музыке.")
            default: throw Failure.message(SocialHTTP.text(error["error_msg"]) ?? "ВК отклонил запрос.")
            }
        }
        guard let result = root?["response"] else { throw Failure.invalid }
        return result
    }

    func account() async throws -> String {
        let items = try await request("users.get", ["fields": "photo_200"]) as? [Row]
        guard let profile = items?.first, profile["id"] != nil else { throw Failure.invalid }
        let name = ["first_name", "last_name"].compactMap { SocialHTTP.text(profile[$0]) }
        return name.isEmpty ? "ВК" : name.joined(separator: " ")
    }

    static func track(_ row: [String: Any]) -> Track? {
        guard let owner = SocialHTTP.text(row["owner_id"]), Int64(owner) != nil,
              let id = SocialHTTP.text(row["id"]), UInt64(id) != nil,
              let title = SocialHTTP.text(row["title"]) else { return nil }
        let album = row["album"] as? Row
        let thumb = album?["thumb"] as? Row
        let cover = ["photo_1200", "photo_600", "photo_300", "photo_68"]
            .compactMap { SocialHTTP.https(thumb?[$0], hosts: hosts) }.first
        return Track(source: .vk, key: "\(owner)_\(id)", title: title,
                     artist: SocialHTTP.text(row["artist"]) ?? "VK Music",
                     album: SocialHTTP.text(album?["title"]) ?? "",
                     duration: SocialHTTP.seconds(row["duration"]), artwork: cover,
                     permalink: URL(string: "https://vk.com/audio\(owner)_\(id)"),
                     isrc: SocialHTTP.text(row["isrc"]), bpm: SocialHTTP.bpm(row["bpm"]),
                     instrumental: row["is_instrumental"] as? Bool,
                     languageCode: SocialHTTP.text(row["language_code"]))
    }

    private func searchRows(_ input: String, offset: Int = 0) async throws -> (items: [Row], next: Int?) {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, offset >= 0 else { return ([], nil) }
        let response = try await request("audio.search", [
            "q": query, "count": "50", "offset": String(offset), "auto_complete": "1", "sort": "2"
        ]) as? Row
        guard let tracks = response?["items"] as? [Row] else { throw Failure.invalid }
        let (next, overflow) = offset.addingReportingOverflow(tracks.count)
        let more = (response?["count"] as? Int).map { next < $0 } ?? (tracks.count == 50)
        return (tracks, !overflow && !tracks.isEmpty && more ? next : nil)
    }

    func searchPage(_ query: String, offset: Int = 0) async throws -> (items: [Track], next: Int?) {
        let page = try await searchRows(query, offset: offset)
        return (page.items.compactMap(Self.track), page.next)
    }

    func search(_ query: String) async throws -> [Track] {
        try await searchPage(query).items
    }

    private func library(_ method: String, fields: [String: String] = [:]) async throws -> [Row] {
        var rows: [Row] = []
        var params = fields
        params["count"] = "100"
        var seen = Set<[String]>()
        while true {
            try Task.checkCancellation()
            params["offset"] = String(rows.count)
            let response = try await request(method, params) as? Row
            guard let page = response?["items"] as? [Row] else { throw Failure.invalid }
            let count = response?["count"] as? Int
            guard !page.isEmpty else { break }
            let keys = page.map { item in
                "\(SocialHTTP.text(item["owner_id"]) ?? "")_\(SocialHTTP.text(item["id"]) ?? "")"
            }
            guard seen.insert(keys).inserted else { throw Failure.message("ВК повторил страницу. Импорт остановлен.") }
            rows.append(contentsOf: page)
            if let count, rows.count >= count { break }
            if count == nil && page.count < 100 { break }
        }
        return rows
    }

    func likes() async throws -> [Track] {
        let rows = try await library("audio.get")
        return rows.compactMap(Self.track)
    }

    func playlists() async throws -> [RemoteList] {
        let profile = try await request("users.get") as? [Row]
        guard let owner = SocialHTTP.text(profile?.first?["id"]) else { throw Failure.invalid }
        let rows = try await library("audio.getPlaylists", fields: ["owner_id": owner])
        return rows.compactMap { row -> RemoteList? in
            guard let id = SocialHTTP.text(row["id"]), UInt64(id) != nil,
                  let title = SocialHTTP.text(row["title"]) else { return nil }
            return RemoteList(id: "\(owner)_\(id)", title: title)
        }
    }

    func tracks(_ list: RemoteList) async throws -> [Track] {
        let parts = list.id.components(separatedBy: "_")
        guard parts.count == 2, Int64(parts[0]) != nil, UInt64(parts[1]) != nil else { throw Failure.invalid }
        let rows = try await library("audio.get", fields: ["owner_id": parts[0], "album_id": parts[1]])
        return rows.compactMap(Self.track)
    }

    func stream(_ track: Track) async throws -> Stream {
        guard track.source == .vk else { throw Failure.invalid }
        let row: Row?
        if track.key.hasPrefix("export-") {
            let identity = RecordingMatch.Identity(track)
            let candidates = try await searchRows(identity.query)
            var mediaByID = [String: Stream]()
            let tracks = candidates.items.compactMap { row -> Track? in
                guard let track = Self.track(row), mediaByID[track.id] == nil,
                      let media = try? Self.playable(row) else { return nil }
                mediaByID[track.id] = media
                return track
            }
            let matches: [Track]
            if track.duration > 0 {
                matches = RecordingMatch.ranked(track, among: tracks)
            } else {
                // Plain-text VK exports do not include duration.
                matches = tracks.filter { identity.matchesMetadata(RecordingMatch.Identity($0)) }
            }
            if let match = matches.first, let media = mediaByID[match.id] { return media }
            row = nil
        } else {
            let pieces = track.key.components(separatedBy: "_")
            guard pieces.count == 2, Int64(pieces[0]) != nil, UInt64(pieces[1]) != nil else {
                throw Failure.invalid
            }
            let response = try await request("audio.getById", ["audios": track.key])
            let rows = (response as? [Row]) ?? ((response as? Row)?["items"] as? [Row])
            row = rows?.first { Self.track($0)?.key == track.key }
        }
        return try Self.playable(row ?? [:])
    }

    static func playable(_ row: [String: Any]) throws -> Stream {
        guard row["is_restricted"] as? Bool != true, row["is_blocked"] as? Bool != true,
              let url = SocialHTTP.https(row["url"], hosts: hosts),
              !SocialHTTP.hasCredentials(url), !url.path.lowercased().contains("audio_api_unavailable"),
              !url.path.isEmpty, url.path != "/" else {
            throw Failure.message("ВК не предоставил доступный поток для этого трека.")
        }
        // AVPlayer follows the signed HLS manifest, including its own segment
        // URLs. Rewriting the path to .mp3 would break the provider signature.
        let hls = ["m3u", "m3u8"].contains(url.pathExtension.lowercased())
        return Stream(url: url, quality: hls ? "VK · HLS" : "VK Music",
                      headers: ["User-Agent": SocialHTTP.userAgent])
    }
}

extension VK {
    static func parseExport(_ text: String) throws -> [Track] {
        guard text.utf8.count <= 4 * 1024 * 1024 else { throw Failure.message("Файл ВК больше 4 МБ.") }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard !trimmed.isEmpty else { throw Failure.message("Список ВК пуст.") }
        let rows: [Row]
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            let json = try JSONSerialization.jsonObject(with: Data(trimmed.utf8))
            let root = json as? Row
            let response = root?["response"] as? Row
            let values = [json as? [Row], root?["tracks"] as? [Row], root?["items"] as? [Row],
                          root?["response"] as? [Row], response?["items"] as? [Row]]
            guard let array = values.compactMap({ $0 }).first else { throw Failure.invalid }
            rows = array
        } else {
            rows = try parseText(trimmed)
        }
        guard !rows.isEmpty else { throw Failure.message("В файле нет треков.") }
        return try rows.enumerated().map { index, row -> Track in
            guard let title = SocialHTTP.text(row["title"]), let artist = SocialHTTP.text(row["artist"])
            else { throw Failure.message("В записи \(index + 1) нет исполнителя или названия.") }
            if let known = track(row) { return known }
            let album = SocialHTTP.text((row["album"] as? Row)?["title"]) ?? SocialHTTP.text(row["album"]) ?? ""
            let duration = row["duration_ms"] == nil
                ? SocialHTTP.seconds(row["duration"]) : SocialHTTP.seconds(row["duration_ms"]) / 1000
            let data = Data("\(artist)\u{0}\(title)\u{0}\(album)\u{0}\(duration)".utf8)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return Track(source: .vk, key: "export-" + digest, title: title, artist: artist,
                         album: album, duration: duration)
        }
    }

    private static func parseText(_ value: String) throws -> [Row] {
        let lines = value.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard let first = lines.first else { return [] }
        let separator = #"\s+[—–-]\s+"#
        if !first.hasPrefix("\""), !first.contains("\t"), first.range(of: separator, options: .regularExpression) != nil {
            return try lines.map { line -> Row in
                guard let split = line.range(of: separator, options: .regularExpression)
                else { throw Failure.message("Нужен формат «Исполнитель — Трек».") }
                return ["artist": String(line[..<split.lowerBound]), "title": String(line[split.upperBound...])]
            }
        }
        guard let delimiter = ["\t", ";", ","].first(where: { first.contains($0) })?.first
        else { throw Failure.message("Поддерживаются JSON, CSV, TSV и «Исполнитель — Трек».") }
        var rows = [[String]](), row = [String](), field = ""
        var quoted = false
        var input = value.makeIterator()
        var char = input.next()
        while let current = char {
            char = input.next()
            if current == "\"" {
                if quoted && char == "\"" { field.append(current); char = input.next() }
                else { quoted.toggle() }
            } else if !quoted && (current == delimiter || current.isNewline) {
                row.append(field)
                field.removeAll(keepingCapacity: true)
                if current.isNewline {
                    if row.contains(where: { !$0.isEmpty }) { rows.append(row) }
                    row.removeAll(keepingCapacity: true)
                }
            } else { field.append(current) }
        }
        guard !quoted else { throw Failure.message("В таблице не закрыты кавычки.") }
        row.append(field)
        rows.append(row)
        let header = rows[0].map { $0.lowercased().trimmingCharacters(in: .whitespaces) }
        let a = header.firstIndex { ["artist", "artists", "исполнитель"].contains($0) }
        let t = header.firstIndex { ["title", "track", "название", "трек"].contains($0) }
        let hasHeader = a != nil && t != nil
        let ai = hasHeader ? (a ?? 0) : 0
        let ti = hasHeader ? (t ?? 1) : 1
        return try rows.dropFirst(hasHeader ? 1 : 0).map { cells -> Row in
            guard cells.indices.contains(ai), cells.indices.contains(ti) else { throw Failure.invalid }
            return ["artist": cells[ai], "title": cells[ti]]
        }
    }
}
