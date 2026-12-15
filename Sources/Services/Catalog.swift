import Foundation

struct Catalog: Sendable {
    let yandex = Yandex()
    let vk = VK()
    let soundcloud = SoundCloud()

    func stream(for track: Track, lossless: Bool) async throws -> Stream {
        var plan = await plan(for: track, lossless: lossless)
        guard case .audio(let stream) = try await plan.next(video: false) else {
            throw RXError.message("Запись доступна только в видеоплеере.")
        }
        return stream
    }

    func directStream(_ track: Track, lossless: Bool) async throws -> Stream {
        switch track.source {
        case .spotify, .youtube: throw RXError.message("Откройте запись в плеере сервиса.")
        case .local: throw RXError.message("Файл недоступен. Добавьте его заново из «Файлов».")
        case .vk: return try await vk.stream(track)
        case .soundcloud: return try await soundcloud.stream(track)
        case .yandex: return try await yandex.stream(track, lossless: lossless)
        }
    }

    func account(_ source: Source) async throws -> String {
        switch source {
        case .yandex: return try await yandex.account()
        case .vk: return try await vk.account()
        case .soundcloud: return try await soundcloud.account()
        case .spotify, .youtube:
            let profile = try await AccountIntegration.shared.refreshProfile(source == .spotify ? .spotify : .google)
            return profile.displayName
        case .local: return source.name
        }
    }

    func likes(_ source: Source) async throws -> [Track] {
        switch source {
        case .yandex: return try await yandex.likes()
        case .vk: return try await vk.likes()
        case .soundcloud: return try await soundcloud.likes()
        case .spotify: return try await AccountIntegration.shared.spotifyTracks(.likes)
        case .youtube: return try await videos(.likes)
        case .local: return []
        }
    }

    func playlists(_ source: Source) async throws -> [RemoteList] {
        switch source {
        case .yandex: return try await yandex.playlists()
        case .vk: return try await vk.playlists()
        case .soundcloud: return try await soundcloud.playlists()
        case .spotify, .youtube:
            let entries = try await AccountIntegration.shared.entries(source == .spotify ? .spotify : .google, collection: .playlists)
            return entries.map { RemoteList(id: $0.key, title: $0.title) }
        case .local: return []
        }
    }

    func tracks(_ list: RemoteList, from source: Source) async throws -> [Track] {
        switch source {
        case .yandex: return try await yandex.tracks(list)
        case .vk: return try await vk.tracks(list)
        case .soundcloud: return try await soundcloud.tracks(list)
        case .spotify: return try await AccountIntegration.shared.spotifyTracks(.playlist(list.id))
        case .youtube: return try await videos(.playlist(list.id))
        case .local: return []
        }
    }

    private func videos(_ collection: LinkedCollection) async throws -> [Track] {
        let entries = try await AccountIntegration.shared.entries(.google, collection: collection)
        return entries.compactMap(\.playback)
    }

    func download(_ track: Track, lossless: Bool, resolved: Stream? = nil) async throws -> Track {
        let media: Stream
        if let resolved { media = resolved }
        else { media = try await stream(for: track, lossless: lossless) }
        guard media.cacheable else { throw RXError.message("Этот поток доступен только для прослушивания.") }
        var request = try MediaHeaders(media.headers).request(for: media.url)
        if UserDefaults.standard.bool(forKey: "wifiDownloads") {
            request.allowsCellularAccess = false
            request.allowsExpensiveNetworkAccess = false
        }
        let (temp, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let type = http.mimeType?.lowercased(), !type.contains("mpegurl"),
              type.hasPrefix("audio/") || type == "application/octet-stream" else {
            throw RXError.message("Источник не вернул аудиофайл.")
        }
        let ext = ["audio/flac": "flac", "audio/x-flac": "flac", "audio/mpeg": "mp3",
                   "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/wav": "wav"][type]
            ?? media.url.pathExtension.lowercased()
        try Task.checkCancellation()
        let copy = try await LocalFiles.importFile(temp, fileExtension: ext)
        var row = track
        row.localFile = copy.localFile
        row.localCover = copy.localCover
        return row
    }
}

extension Stream {
    var cacheable: Bool {
        guard SocialHTTP.safeURL(url), !preview, headers.allSatisfy({ field, value in
            field.lowercased() == "user-agent" && value.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return false }
        let name = url.pathExtension.lowercased()
        return !["m3u", "m3u8", "mpd"].contains(name) && !quality.uppercased().contains("HLS")
    }
}
