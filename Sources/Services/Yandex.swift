import CryptoKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A single session owns the revision of the liked library and a rotor cursor.
/// Short-lived audio URLs are resolved only when the player opens a track.
actor Yandex {
    static let defaultClient = "YandexMusicAndroid/24023621"
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    private let send: Transport
    private let credential: @Sendable () -> String?
    private let signingKey: @Sendable () -> String?
    private let client: String
    private var likedLibrary: (uid: String, revision: String, tracks: [Track])?
    private let preferences: @Sendable () -> WavePreferences?
    private var rotor: RotorSession?
    private var rotorAccount: SHA256.Digest?
    private var waveTicket = UUID()
    private var settingsTicket = UUID()
    private var lastSettings: (station: String, values: [String: String])?
    private var settingsWrite: Task<Void, Error>?
    private var profileID: (account: SHA256.Digest, uid: String)?
    private var rateLimitUntil = Date.distantPast
    private var generation = 0

    init(
        credential: @escaping @Sendable () -> String? = { Keychain.read("yandex") },
        signingKey: @escaping @Sendable () -> String? = { Keychain.read("yandex.signingKey") },
        preferences: @escaping @Sendable () -> WavePreferences? = { WavePreferences.stored() },
        transport: Transport? = nil
    ) {
        self.credential = credential
        self.signingKey = signingKey
        self.preferences = preferences
        self.client = Self.setting("YandexMusicClient") ?? Self.defaultClient
        if let transport {
            self.send = transport
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 35
            let session = URLSession(configuration: config)
            self.send = { request in
                let (data, response) = try await session.data(for: request, delegate: YandexRedirects())
                guard let response = response as? HTTPURLResponse else { throw YandexError.invalidResponse }
                if response.statusCode == 429, let delay = response.value(forHTTPHeaderField: "Retry-After") {
                    if let seconds = TimeInterval(delay), seconds.isFinite, seconds > 0 {
                        throw YandexThrottle(until: Date().addingTimeInterval(seconds))
                    }
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                    if let until = formatter.date(from: delay), until > Date() {
                        throw YandexThrottle(until: until)
                    }
                }
                return (data, response.statusCode)
            }
        }
    }

    nonisolated static func loginURL(state: String) throws -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "oauth.yandex.ru"
        url.path = "/authorize"
        let clientID = setting("YandexMusicOAuthClientID") ?? "23cabbbdc6cd418abb4b39c32c41195d"
        url.queryItems = [
            URLQueryItem(name: "response_type", value: "token"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "state", value: state)
        ]
        guard !state.isEmpty, let target = url.url else { throw YandexError.invalidAddress }
        return target
    }

    private static func setting(_ name: String) -> String? {
        let raw = Bundle.main.object(forInfoDictionaryKey: name) as? String
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, !value.hasPrefix("$("),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    func reset() {
        generation += 1
        likedLibrary = nil
        profileID = nil
        rotorAccount = nil
        lastSettings = nil
        settingsTicket = UUID()
        settingsWrite?.cancel()
        settingsWrite = nil
        resetWave()
    }

    func resetWave() {
        waveTicket = UUID()
        rotor = nil
    }

    private var token: String? {
        guard let value = credential()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    private func signedIn() throws -> String {
        guard let token else { throw YandexError.signIn }
        return token
    }

    private func profile(_ auth: String) async throws -> (uid: String, name: String) {
        let result = try await api(["account", "status"], auth: auth)
        let account = result["account"]
        guard let uid = account["uid"].string else { throw YandexError.invalidResponse }
        profileID = (SHA256.hash(data: Data(auth.utf8)), uid)
        let name = account["displayName", "display_name", "fullName", "full_name", "login"].string
            ?? result["defaultEmail", "default_email"].string ?? uid
        return (uid, name + (result["plus"]["hasPlus", "has_plus"].flag ? " · Плюс" : ""))
    }

    func account() async throws -> String {
        try await profile(signedIn()).name
    }

    func search(_ query: String, page: Int = 0) async throws -> [Track] {
        try await searchPage(query, page: page).items
    }

    func searchPage(_ query: String, page: Int = 0) async throws -> (items: [Track], hasMore: Bool) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, page >= 0 else { return ([], false) }
        let result = try await api(["search"], auth: token, query: [
            "text": text, "type": "track", "page": String(page), "nocorrect": "false"
        ])
        let tracks = result["tracks"]
        guard let rows = tracks["results"].array, !rows.isEmpty else { return ([], false) }
        let size = max(1, tracks["perPage", "per_page"].string.flatMap(Int.init) ?? 20)
        let total = tracks["total"].string.flatMap(Int.init)
        let hasMore = total.map { $0 > 0 && page < ($0 - 1) / size } ?? (rows.count >= size)
        return (rows.compactMap(Self.track), hasMore)
    }

    /// Public catalogue data. Never forward a user's music credentials to artwork hosts.
    func artistRadio(_ card: ArtistCard) async throws -> ArtistRadio {
        var artist = card
        if artist.catalogID == nil {
            let result = try await api(["search"], query: [
                "type": "artist", "text": card.name, "page": "0", "nocorrect": "true"
            ], timeout: 7)
            let rows = result["artists"]["results"].array ?? []
            guard let match = rows.compactMap(Self.artistCard).first(where: { $0.id == card.id }) else {
                throw YandexError.invalidResponse
            }
            artist = match
        }
        guard let id = artist.catalogID, UInt64(id) != nil else { throw YandexError.invalidAddress }
        let info = try await api(["artists", id, "brief-info"], timeout: 8)
        let songs = (info["popularTracks"].array ?? []).compactMap(Self.track)
        var used: Set<String> = [artist.id]
        let similar = (info["similarArtists"].array ?? []).compactMap(Self.artistCard).filter {
            used.insert($0.id).inserted
        }
        return ArtistRadio(artist: artist, similar: similar, popular: songs.unique())
    }

    private static func artistCard(_ item: YandexJSON) -> ArtistCard? {
        guard let name = item["name"].string, let id = item["id"].string, UInt64(id) != nil,
              !item["various"].flag else { return nil }
        let path = item["cover"]["uri"].string ?? item["ogImage"].string
        return ArtistCard(name: name, catalogID: id, picture: path.flatMap(Self.artwork))
    }

    func chart() async throws -> [Track] {
        let result = try await api(["landing3", "chart"])
        let chart = result["chart"]
        if let uuid = chart["playlistUuid", "playlist_uuid"].string {
            return try await playlistTracks(["playlist", uuid], auth: nil).1
        }
        guard let rows = chart["tracks"].array else { throw YandexError.invalidResponse }
        return rows.compactMap(Self.track)
    }

    func playlists() async throws -> [RemoteList] {
        let auth = try signedIn()
        let uid = try await profile(auth).uid
        let result = try await api(["users", uid, "playlists", "list"], auth: auth)
        guard let rows = result.array else { throw YandexError.invalidResponse }
        return rows.compactMap { row in
            guard let kind = row["kind"].string, let title = row["title"].string else { return nil }
            let owner = row["uid"].string ?? uid
            return RemoteList(id: "\(owner)/\(kind)", title: title)
        }
    }

    func tracks(_ list: RemoteList) async throws -> [Track] {
        let parts = list.id.components(separatedBy: "/")
        let path: [String]
        switch parts.count {
        case 1: path = ["playlist", parts[0]]
        case 2: path = ["users", parts[0], "playlists", parts[1]]
        default: throw YandexError.invalidAddress
        }
        return try await playlistTracks(path, auth: token).1
    }

    func playlist(_ url: URL) async throws -> (RemoteList, [Track]) {
        let domains = ["ru", "com", "by", "kz", "uz", "am", "az", "ge", "md", "kg", "tj", "co.il"]
        guard let host = url.host?.lowercased(), domains.contains(where: { host == "music.yandex." + $0 }),
              url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else {
            throw YandexError.invalidAddress
        }
        let path = url.pathComponents.filter { $0 != "/" }
        if path.count == 4, path[0] == "users", path[2] == "playlists" {
            return try await playlistTracks(path, auth: token)
        }
        if path.count == 2, ["playlist", "playlists"].contains(path[0]) {
            return try await playlistTracks(["playlist", path[1]], auth: token)
        }
        throw YandexError.invalidAddress
    }

    private func playlistTracks(_ path: [String], auth: String?) async throws -> (RemoteList, [Track]) {
        let result = try await api(path, auth: auth)
        guard let rows = result["tracks"].array else { throw YandexError.invalidResponse }
        let id = path.count == 4 ? "\(path[1])/\(path[3])" : path[1]
        let list = RemoteList(id: id, title: result["title"].string ?? "Яндекс Музыка")
        // Some playlist responses contain only references for a portion of the rows.
        // Hydrate those references without rearranging the already expanded songs.
        var known = [String: Track]()
        var ids = [TrackID]()
        for row in rows {
            let item = row["track"].value == nil ? row : row["track"]
            if let full = Self.track(row) {
                known[full.key] = full
                ids.append((full.key, full.key))
            } else if let id = Self.trackID(item) ?? Self.trackID(row) {
                ids.append(id)
            }
        }
        let tracks: [Track]
        if let auth {
            tracks = try await hydrate(ids, auth: auth, known: known)
        } else {
            tracks = ids.compactMap { known[$0.key] }
        }
        if !rows.isEmpty && tracks.isEmpty { throw YandexError.invalidResponse }
        return (list, tracks)
    }

    func likes() async throws -> [Track] {
        let current = generation
        let auth = try signedIn()
        let uid = try await profile(auth).uid
        let previous = likedLibrary?.uid == uid ? likedLibrary : nil
        let result = try await api(
            ["users", uid, "likes", "tracks"], auth: auth,
            query: ["if-modified-since-revision": previous?.revision ?? "0"],
            allowUnchanged: previous != nil
        )
        if result.value == nil, let previous { return previous.tracks }
        let library = result["library"]
        guard let entries = library["tracks"].array else { throw YandexError.invalidResponse }
        let order = Self.likeOrder(entries.map { $0["timestamp"].string })
        let ids = order.compactMap { Self.trackID(entries[$0]) }
        if !entries.isEmpty && ids.isEmpty { throw YandexError.invalidResponse }
        let tracks = try await hydrate(ids, auth: auth)
        try Task.checkCancellation()
        guard current == generation, token == auth else { throw CancellationError() }
        // Never install a truncated snapshot as the authoritative revision.
        if tracks.count == ids.count, let revision = library["revision"].string {
            likedLibrary = (uid, revision, tracks)
        }
        return tracks
    }

    func favoriteArtists() async throws -> [String] {
        let auth = try signedIn()
        let uid = try await profile(auth).uid
        let result = try await api(["users", uid, "likes", "artists"], auth: auth, query: ["with-timestamps": "true"])
        guard let rows = result.array else { throw YandexError.invalidResponse }
        return Self.likeOrder(rows.map { $0["timestamp"].string }).compactMap {
            rows[$0]["artist"]["name"].string ?? rows[$0]["name"].string
        }
    }

    func history() async throws -> [Track] {
        let auth = try signedIn()
        let result = try await api(["music-history"], auth: auth, query: ["fullModelsCount": "100"])
        guard let tabs = result["historyTabs", "history_tabs"].array else { throw YandexError.invalidResponse }
        var ids: [TrackID] = []
        var known: [String: Track] = [:]
        for tab in tabs {
            for group in tab["items"].array ?? [] {
                for item in group["tracks"].array ?? [] where item["type"].string?.lowercased() == "track" {
                    let data = item["data"]
                    guard let id = Self.trackID(data["itemId", "item_id"]) else { continue }
                    ids.append(id)
                    if let track = Self.track(data["fullModel", "full_model"]) { known[id.key] = track }
                }
            }
        }
        return try await hydrate(ids, auth: auth, known: known)
    }

    private typealias TrackID = (key: String, composite: String)

    private static func trackID(_ json: YandexJSON) -> TrackID? {
        guard let key = json["id", "trackId", "track_id"].string else { return nil }
        let album = json["albumId", "album_id"].string
        return (key, album.map { "\(key):\($0)" } ?? key)
    }

    private func hydrate(_ ids: [TrackID], auth: String, known: [String: Track] = [:]) async throws -> [Track] {
        var indexed = known
        var fetched = Set<String>()
        let missing = ids.filter { known[$0.key] == nil && fetched.insert($0.composite).inserted }
        for start in stride(from: 0, to: missing.count, by: 100) {
            try Task.checkCancellation()
            let batch = missing[start...].prefix(100).map { $0.composite }.joined(separator: ",")
            let result = try await api(["tracks"], auth: auth, form: ["track-ids": batch, "with-positions": "true"])
            guard let rows = result.array else { throw YandexError.invalidResponse }
            for track in rows.compactMap(Self.track) { indexed[track.key] = track }
        }
        let output = ids.compactMap { indexed[$0.key] }
        if output.isEmpty && !ids.isEmpty { throw YandexError.invalidResponse }
        return output
    }

    private struct TimestampParser {
        private let normal = ISO8601DateFormatter()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()

        func seconds(_ value: String?) -> Double? {
            guard let value else { return nil }
            if let number = Double(value), number.isFinite, number > 0 {
                return number >= 1_000_000_000_000 ? number / 1_000 : number
            }
            return (fractional.date(from: value) ?? normal.date(from: value))?.timeIntervalSince1970
        }
    }

    /// Keep server order for equal timestamps, including entries without a date.
    static func likeOrder(_ timestamps: [String?]) -> [Int] {
        let parser = TimestampParser()
        let seconds = timestamps.map { parser.seconds($0) ?? -.infinity }
        return seconds.indices.sorted { lhs, rhs in
            if seconds[lhs] == seconds[rhs] { return lhs < rhs }
            return seconds[lhs] > seconds[rhs]
        }
    }

    private static func stationFor(_ seed: Track?) -> String {
        if let seed, seed.source == .yandex, let id = seed.key.split(separator: ":").first,
           !id.isEmpty, id.allSatisfy(\.isNumber) {
            return "track:\(id)"
        }
        return "user:onyourwave"
    }

    private func prepareRotor(_ auth: String) {
        let account = SHA256.hash(data: Data(auth.utf8))
        guard account != rotorAccount else { return }
        resetWave()
        settingsTicket = UUID()
        settingsWrite?.cancel()
        settingsWrite = nil
        lastSettings = nil
        rotorAccount = account
    }

    func applyWavePreferences(_ prefs: WavePreferences, seed: Track?) async throws {
        guard let auth = token else { return }
        prepareRotor(auth)
        let station = rotor?.station ?? Self.stationFor(seed)
        try await synchronize(prefs, station: station, auth: auth)
    }

    /// Serialize station changes. A slower response from an earlier selection
    /// must never replace a more recent one, even across task cancellation.
    private func synchronize(_ prefs: WavePreferences, station: String, auth: String) async throws {
        try Task.checkCancellation()
        let values = prefs.stationSettings
        if let lastSettings, lastSettings.station == station, lastSettings.values == values {
            let ticket = settingsTicket
            if let settingsWrite { try await settingsWrite.value }
            try Task.checkCancellation()
            guard ticket == settingsTicket, auth == token else { throw CancellationError() }
            return
        }
        let ticket = UUID()
        settingsTicket = ticket
        let previous = settingsWrite
        let task = Task {
            if let previous { _ = await previous.result }
            try Task.checkCancellation()
            guard ticket == settingsTicket, auth == token else { throw CancellationError() }
            let path = ["rotor", "station", station]
            let result: YandexJSON
            do {
                // The modern settings2 station model is written at /settings3.
                result = try await api(path + ["settings3"], auth: auth, jsonBody: values, timeout: 7)
            } catch YandexError.status(let status) where status == 404 || status == 405 {
                guard ticket == settingsTicket, auth == token else { throw CancellationError() }
                result = try await api(path + ["settings2"], auth: auth, jsonBody: values, timeout: 7)
            }
            guard result.string == "ok" || result.flag else { throw YandexError.invalidResponse }
        }
        lastSettings = (station, values)
        settingsWrite = task
        do {
            try await task.value
        } catch {
            if ticket == settingsTicket { settingsWrite = nil; lastSettings = nil }
            throw error
        }
        guard ticket == settingsTicket else { throw CancellationError() }
        settingsWrite = nil
        // The player dropped the speculative tail when the filter changed.
        // Continue from the audible track, not the last discarded page.
        if let session = rotor, session.station == station { rotor?.cursor = session.current?.key }
        try Task.checkCancellation()
    }

    func wave(_ seed: Track?) async throws -> [Track] {
        let auth = try signedIn()
        prepareRotor(auth)
        let ticket = UUID()
        waveTicket = ticket
        if rotor == nil { rotor = RotorSession(station: Self.stationFor(seed)) }
        guard let session = rotor else { throw CancellationError() }
        let station = session.station
        // Leave the provider's existing defaults untouched until a local preference was saved.
        if let prefs = preferences() {
            try await synchronize(prefs, station: station, auth: auth)
        }
        var cursor = rotor?.cursor
        var pages = [RotorSession.Batch]()
        var seen = Set<String>()
        var output: [Track] = []
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard ticket == waveTicket, auth == token else { throw CancellationError() }
            var params = ["settings2": "true"]
            params["queue"] = cursor
            let result: YandexJSON
            do {
                result = try await api(["rotor", "station", station, "tracks"], auth: auth, query: params, timeout: 6)
            } catch {
                try Task.checkCancellation()
                if output.isEmpty || error is CancellationError { throw error }
                break
            }
            guard let sequence = result["sequence"].array else { throw YandexError.invalidResponse }
            let rows = sequence.compactMap { Self.track($0["track"]) }
                .filter { $0.id != seed?.id && seen.insert($0.id).inserted }
            output += rows
            if !rows.isEmpty {
                pages.append(.init(id: result["batchId", "batch_id", "batchID"].string, keys: Set(rows.map(\.key))))
            }
            guard let next = sequence.last?["track"]["id"].string, next != cursor else {
                cursor = nil
                break
            }
            cursor = next
            if output.count >= 10 { break }
        }
        try Task.checkCancellation()
        guard ticket == waveTicket, auth == token, session.id == rotor?.id else { throw CancellationError() }
        rotor?.append(pages, cursor: cursor)
        return output
    }

    func feedback(_ event: WaveFeedback, track: Track, seconds: Double = 0, inWave: Bool = true) async throws {
        try Task.checkCancellation()
        guard track.source == .yandex, let auth = token, !track.key.isEmpty else { return }
        let account = SHA256.hash(data: Data(auth.utf8))
        let epoch = generation
        if let rating = event.ratingPath {
            // Likes are library mutations. Station feedback only accepts playback events.
            guard preferences()?.syncRatings ?? true else { return }
            let components = track.key.components(separatedBy: ":")
            guard (1...2).contains(components.count), components.allSatisfy({ UInt64($0) != nil }) else {
                throw YandexError.invalidAddress
            }
            let uid: String
            if let profileID, profileID.account == account { uid = profileID.uid }
            else { uid = try await profile(auth).uid }
            guard generation == epoch, auth == token, preferences()?.syncRatings ?? true else {
                throw CancellationError()
            }
            let result = try await api(
                ["users", uid, rating.collection, "tracks", rating.action],
                auth: auth, form: ["track-ids": track.key], timeout: 7
            )
            guard result["revision"].string != nil || result.string == "ok" || result.flag else {
                throw YandexError.invalidResponse
            }
            if generation == epoch { likedLibrary = nil }
            return
        }

        guard inWave, let type = event.playbackType, rotorAccount == account, let session = rotor,
              let batch = session.batch(for: track.key) else { return }
        let path = ["rotor", "station", session.station, "feedback"]
        let query = batch.id.map { ["batch-id": $0] } ?? [:]
        let stamp = ISO8601DateFormatter().string(from: Date())
        var body: [String: Any] = ["type": type, "timestamp": stamp, "trackId": track.key]
        if event == .started {
            guard session.current?.key != track.key else { return }
            // Prefetching a station does not mean the user actually started listening.
            if !session.started {
                _ = try await api(path, auth: auth, query: query, jsonBody: [
                    "type": "radioStarted", "timestamp": stamp, "from": "mobile-radio-\(session.station)"
                ], timeout: 6)
                guard session.id == rotor?.id else { throw CancellationError() }
                rotor?.started = true
            }
            rotor?.current = (track.key, batch)
        } else {
            guard session.current?.key == track.key else { return }
            let elapsed = seconds.isFinite ? max(0, seconds) : 0
            body["totalPlayedSeconds"] = track.duration > 0 ? min(track.duration, elapsed) : elapsed
            rotor?.current = nil
        }
        let result = try await api(path, auth: auth, query: query, jsonBody: body, timeout: 6)
        guard result.string == "ok" || result.flag else { throw YandexError.invalidResponse }
    }

    private static func track(_ row: YandexJSON) -> Track? {
        let item = row["track"].value == nil ? row : row["track"]
        guard let id = item["id", "realId", "real_id"].string ?? row["id"].string,
              let title = item["title"].string else { return nil }
        let artists = (item["artists"].array ?? []).compactMap { $0["name"].string }
        let name = artists.isEmpty ? item["ugcArtistName", "ugc_artist_name"].string : artists.joined(separator: ", ")
        guard let artist = name else { return nil }
        let album = item["albums"].array?.first
        let cover = item["coverUri", "cover_uri"].string ?? album?["coverUri", "cover_uri"].string
            ?? item["ogImage", "og_image"].string
        let duration = item["durationMs", "duration_ms"].string.flatMap(Double.init) ?? 0
        let link = URL(string: "https://music.yandex.ru/track")?.appendingPathComponent(id)
        let bpm = item["bpm"].string.flatMap(Double.init).flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        // A missing lyric transcript is not evidence that the recording has no vocals.
        let instrumental = item["instrumental", "isInstrumental", "is_instrumental"].value as? Bool
        let language = item["languageCode", "language", "language_code"].string ?? item["lyricsInfo"]["language"].string
        return Track(
            source: .yandex, key: id, title: title, artist: artist, album: album?["title"].string ?? "",
            duration: duration.isFinite ? max(0, duration / 1_000) : 0,
            artwork: cover.flatMap(Self.artwork), permalink: link, isrc: item["isrc"].string,
            bpm: bpm, instrumental: instrumental, languageCode: language?.lowercased()
        )
    }

    private static func artwork(_ raw: String) -> URL? {
        var path = raw.replacingOccurrences(of: "%%", with: "1000x1000")
            .replacingOccurrences(of: "{size}", with: "1000x1000")
        for prefix in ["https://", "http://", "//"] where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            break
        }
        return YandexCDN.url("https://" + path)
    }

    func stream(_ track: Track, lossless: Bool) async throws -> Stream {
        guard track.source == .yandex else { throw YandexError.invalidAddress }
        let auth = try signedIn()
        let epoch = generation
        if lossless, let key = signingKey()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            do {
                if let flac = try await rawFLAC(track.key, auth: auth, key: key) {
                    try checkSession(epoch, auth: auth)
                    return flac
                }
            } catch YandexError.signIn {
                throw YandexError.signIn
            } catch YandexError.status(429) {
                throw YandexError.status(429)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try checkSession(epoch, auth: auth)
                // If this account or recording has no raw FLAC, try the other tiers.
            }
        }
        try checkSession(epoch, auth: auth)
        let result = try await api(["tracks", track.key, "download-info"], auth: auth)
        guard let rows = result.array else { throw YandexError.invalidResponse }
        let options = rows.compactMap(Rendition.init).sorted { lhs, rhs in
            if lhs.preview != rhs.preview { return !lhs.preview }
            return lhs.kbps > rhs.kbps
        }
        for item in options {
            try checkSession(epoch, auth: auth)
            var url = item.direct
            if url == nil, let infoURL = item.info {
                var request = URLRequest(url: infoURL)
                request.timeoutInterval = 10
                request.httpShouldHandleCookies = false
                // The storage host receives the signed ticket, never the OAuth header.
                do {
                    let (data, status) = try await perform(request, auth: auth)
                    if status == 200 { url = Self.audioURL(data, codec: item.codec) }
                } catch YandexError.status(429) {
                    throw YandexError.status(429)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // This ticket failed. A lower bitrate of the same recording may still work.
                    continue
                }
            }
            try checkSession(epoch, auth: auth)
            if let url { return Stream(url: url, quality: item.label) }
        }
        try checkSession(epoch, auth: auth)
        throw YandexError.noAudio
    }

    private struct Rendition {
        let codec: String
        let kbps: Int
        let preview: Bool
        let info: URL?
        let direct: URL?
        var label: String {
            let rate = kbps > 0 ? " · \(kbps) кбит/с" : ""
            return codec.uppercased() + rate + (preview ? " · Фрагмент" : "")
        }

        init?(_ json: YandexJSON) {
            guard let codec = json["codec"].string?.lowercased(), Self.route(codec) != nil,
                  json["key"].string == nil, json["transport"].string?.lowercased() != "encraw" else { return nil }
            self.codec = codec
            kbps = json["bitrateInKbps", "bitrate_in_kbps", "bitrate"].string.flatMap(Int.init) ?? 0
            preview = json["preview"].flag
            info = json["downloadInfoUrl", "download_info_url"].string.flatMap(YandexCDN.url)
            let links = [json["url"], json["directLink", "direct_link"]] + (json["urls"].array ?? [])
            direct = links.lazy.compactMap { $0.string.flatMap(YandexCDN.url) }.first
            guard info != nil || direct != nil else { return nil }
        }

        static func route(_ codec: String) -> String? {
            switch codec.lowercased() {
            case "mp3": "get-mp3"
            case "aac", "he-aac", "aac-mp4", "he-aac-mp4": "get-aac"
            default: nil
            }
        }
    }

    private func rawFLAC(_ id: String, auth: String, key: String) async throws -> Stream? {
        let timestamp = String(Int(Date().timeIntervalSince1970))
        guard let trackID = id.split(separator: ":").first.map(String.init) else { return nil }
        let quality = "lossless", codec = "flac-mp4", transport = "raw"
        let message = timestamp + trackID + quality + codec + transport
        let signature = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8), using: SymmetricKey(data: Data(key.utf8))
        )
        let sign = Data(signature).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let result = try await api(["get-file-info"], auth: auth, query: [
            "ts": timestamp, "trackId": trackID, "quality": quality,
            "codecs": codec, "transports": transport, "sign": sign
        ])
        let info = result["downloadInfo", "download_info"]
        guard info["transport"].string == "raw", info["key"].string == nil, !info["preview"].flag,
              let format = info["codec"].string?.lowercased(), ["flac", "flac-mp4"].contains(format) else { return nil }
        let addresses = [info["url"]] + (info["urls"].array ?? [])
        guard let url = addresses.compactMap({ $0.string.flatMap(YandexCDN.url) }).first else { return nil }
        return Stream(url: url, quality: "FLAC")
    }

    /// The download-info ticket is short lived. Its checksum is part of the CDN path.
    static func audioURL(_ data: Data, codec: String) -> URL? {
        guard let route = Rendition.route(codec), let ticket = YandexTicket.parse(data),
              let host = ticket["host"], let path = ticket["path"], let salt = ticket["s"],
              let ts = ticket["ts"], !ts.isEmpty, ts.utf8.allSatisfy({ (48...57).contains($0) }),
              !salt.isEmpty, path.first == "/", path.count > 1, !path.hasPrefix("//"),
              !path.contains("#"), !path.contains("\\"),
              let decoded = path.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let base = YandexCDN.url("https://" + host), base.host?.lowercased() == host.lowercased()
        else { return nil }
        let input = "XGRlBW9FXlekgbPrRHuSiA" + path.dropFirst() + salt
        let digest = Insecure.MD5.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        return YandexCDN.url("https://\(host)/\(route)/\(digest)/\(ts)\(path)")
    }

    private func checkSession(_ epoch: Int, auth: String?) throws {
        try Task.checkCancellation()
        guard epoch == generation, auth == nil || token == auth else { throw CancellationError() }
    }

    /// The account is checked locally for both requests. Only api() attaches its OAuth header.
    private func perform(_ request: URLRequest, auth: String?) async throws -> (Data, Int) {
        let epoch = generation
        try checkSession(epoch, auth: auth)
        if rateLimitUntil > Date() { throw YandexError.status(429) }
        let response: (Data, Int)
        do {
            response = try await send(request)
        } catch {
            try checkSession(epoch, auth: auth)
            if let limit = error as? YandexThrottle {
                rateLimitUntil = max(rateLimitUntil, limit.until)
                throw YandexError.status(429)
            }
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw error
        }
        try checkSession(epoch, auth: auth)
        if response.1 == 429 {
            rateLimitUntil = max(rateLimitUntil, Date().addingTimeInterval(60))
            throw YandexError.status(429)
        }
        return response
    }

    private func api(
        _ path: [String], auth: String? = nil,
        query: [String: String] = [:], form: [String: String] = [:],
        jsonBody: [String: Any]? = nil,
        allowUnchanged: Bool = false, timeout: TimeInterval = 15
    ) async throws -> YandexJSON {
        guard path.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && !part.contains("/") && !part.contains("\\")
        }) else { throw YandexError.invalidAddress }
        var target = URLComponents()
        target.scheme = "https"
        target.host = "api.music.yandex.net"
        target.path = "/" + path.joined(separator: "/")
        if !query.isEmpty { target.percentEncodedQuery = Self.encoded(query) }
        guard let url = target.url else { throw YandexError.invalidAddress }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(client, forHTTPHeaderField: "X-Yandex-Music-Client")
        request.setValue("ru", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let auth { request.setValue("OAuth \(auth)", forHTTPHeaderField: "Authorization") }
        if let jsonBody {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        } else if !form.isEmpty {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.encoded(form).utf8)
        }
        let (data, status) = try await perform(request, auth: auth)
        switch status {
        case 401: throw YandexError.signIn
        case 403: throw YandexError.denied
        case 204 where request.httpMethod == "POST": return YandexJSON("ok")
        case 202 where allowUnchanged && data.isEmpty: return YandexJSON(nil)
        case 200...299: break
        default: throw YandexError.status(status)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let result = YandexJSON(json)["result"].value else { throw YandexError.invalidResponse }
        return YandexJSON(result)
    }

    private static func encoded(_ pairs: [String: String]) -> String {
        var url = URLComponents()
        url.queryItems = pairs.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Neither the user's search term nor base64 signatures should lose literal pluses.
        return (url.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }
}

private struct YandexThrottle: Error {
    let until: Date
}

/// downloadInfoUrl returns the same four signed fields as either XML or JSON.
/// Never combine a value from a malformed document with fields from another format.
private final class YandexTicket: NSObject, XMLParserDelegate {
    private static let names: Set<String> = ["host", "path", "ts", "s"]
    private var fields = [String: String]()
    private var depth = 0
    private var active: String?
    private var buffer = ""

    static func parse(_ data: Data) -> [String: String]? {
        guard !data.isEmpty, data.count < 64 * 1024 else { return nil }
        let fields: [String: String]
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let object = json["result"] as? [String: Any] ?? json
            var values = object.compactMapValues { $0 as? String }
            // JSONSerialization bridges booleans to NSNumber too. They aren't timestamps.
            if let timestamp = object["ts"] as? NSNumber, String(cString: timestamp.objCType) != "c" {
                values["ts"] = timestamp.stringValue
            }
            fields = values
        } else {
            guard let text = String(data: data, encoding: .utf8), !text.contains("\0"),
                  !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { return nil }
            let parser = XMLParser(data: data)
            let ticket = YandexTicket()
            parser.delegate = ticket
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            guard parser.parse(), parser.parserError == nil, ticket.depth == 0 else { return nil }
            fields = ticket.fields
        }
        guard names.isSubset(of: fields.keys) else { return nil }
        return fields.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        depth += 1
        guard active == nil else { return parser.abortParsing() }
        guard depth == 2, Self.names.contains(name) else { return }
        guard fields[name] == nil else { return parser.abortParsing() }
        active = name
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if active != nil { buffer.append(string) }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        if active != nil { buffer.append(String(decoding: data, as: UTF8.self)) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if depth == 2, active == name {
            fields[name] = buffer
            active = nil
        }
        depth -= 1
    }
}

private enum YandexCDN {
    static func url(_ address: String) -> URL? {
        guard address.rangeOfCharacter(from: .controlCharacters) == nil,
              !address.contains("\\"), let url = URL(string: address), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, (url.port ?? 443) == 443,
              let host = url.host?.lowercased(),
              !host.hasPrefix("."), !host.contains(".."),
              url.host(percentEncoded: true)?.lowercased() == host,
              ["yandex.net", "yandex.ru", "yandex.com", "yandexcloud.net"].contains(where: {
                  host == $0 || host.hasSuffix("." + $0)
              }) else { return nil }
        return url
    }
}

private final class YandexRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // API headers and POST bodies stay on the API origin, even on a 307/308.
        guard let source = task.originalRequest?.url, let url = request.url,
              YandexCDN.url(url.absoluteString) != nil else { return completionHandler(nil) }
        if source.host?.lowercased() == "api.music.yandex.net" {
            completionHandler(url.host?.lowercased() == "api.music.yandex.net" ? request : nil)
        } else {
            var ticket = request
            ticket.setValue(nil, forHTTPHeaderField: "Authorization")
            ticket.setValue(nil, forHTTPHeaderField: "X-Yandex-Music-Client")
            ticket.setValue(nil, forHTTPHeaderField: "Cookie")
            completionHandler(ticket)
        }
    }
}

private enum YandexError: LocalizedError {
    case invalidAddress, invalidResponse, signIn, denied, noAudio, status(Int)

    var errorDescription: String? {
        switch self {
        case .invalidAddress: return "Проверьте ссылку Яндекс Музыки."
        case .invalidResponse: return "Яндекс Музыка вернула неполные данные."
        case .signIn: return "Для этого действия войдите в Яндекс Музыку."
        case .denied: return "Яндекс Музыка ограничила доступ. Проверьте подписку и доступность в регионе."
        case .noAudio: return "Яндекс Музыка не предоставила доступный аудиопоток."
        case .status(429): return "Яндекс Музыка временно ограничила частоту запросов. Повторите позже."
        case .status(let code): return "Яндекс Музыка вернула ошибку HTTP \(code)."
        }
    }
}

private struct YandexJSON {
    let value: Any?

    init(_ value: Any?) { self.value = value }

    subscript(_ names: String...) -> YandexJSON {
        let map = value as? [String: Any]
        for name in names {
            if let found = map?[name], !(found is NSNull) { return YandexJSON(found) }
        }
        return YandexJSON(nil)
    }

    var array: [YandexJSON]? { (value as? [Any])?.map(YandexJSON.init) }
    var string: String? {
        let raw = (value as? String) ?? (value as? NSNumber)?.stringValue
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty, trimmed != "null" else { return nil }
        return trimmed
    }
    var flag: Bool { (value as? Bool) == true || string?.lowercased() == "true" }
}
