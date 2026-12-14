import Foundation

extension Catalog {
    var hasSoundCloud: Bool {
        Keychain.read("soundcloud") != nil || SocialHTTP.config("SoundCloudPublicClientID") != nil
    }
    var hasYouTube: Bool {
        AccountIntegration.profile(.google) != nil || SocialHTTP.config("YouTubeAPIKey") != nil
    }

    private func match(_ original: Track, provider: Source, lossless: Bool) async -> Stream? {
        guard !Task.isCancelled else { return nil }
        let query = original.artist + " " + original.title
        do {
            let hits: [Track]
            switch provider {
            case .yandex: hits = try await yandex.search(query)
            case .soundcloud: hits = try await soundcloud.search(query)
            default: return nil
            }
            for item in RecordingMatch.ranked(original, among: hits) where item.source == provider {
                try Task.checkCancellation()
                do {
                    let stream = try await directStream(item, lossless: lossless)
                    guard !stream.preview else { continue }
                    return Stream(url: stream.url, quality: provider.name + " · " + stream.quality,
                                  headers: stream.headers, matched: item)
                } catch { try Task.checkCancellation() }
            }
        } catch { return nil }
        return nil
    }

    /// Keep the Spotify entry in playlists, history and Now Playing. Authentication
    /// and signed stream URLs always belong to the independently selected provider.
    func matchedStream(_ original: Track, lossless: Bool) async throws -> Stream {
        guard original.source == .spotify, original.duration > 0 else {
            throw RXError.message("Для точного совпадения нужны исполнитель, название и длительность записи.")
        }
        let providers: [Source] = (Keychain.read("yandex") == nil ? [] : [.yandex])
            + (hasSoundCloud ? [.soundcloud] : [])
        let audio = await withTaskGroup(of: Stream?.self, returning: Stream?.self) { tasks in
            for source in providers {
                tasks.addTask { await match(original, provider: source, lossless: lossless) }
            }
            var choice: Stream?
            for await candidate in tasks {
                guard let candidate else { continue }
                if candidate.quality.uppercased().contains("FLAC") || candidate.quality.contains("320") {
                    tasks.cancelAll()
                    return candidate
                }
                if choice == nil || Self.bitrate(candidate) > Self.bitrate(choice) { choice = candidate }
            }
            return choice
        }
        try Task.checkCancellation()
        guard let audio else { throw RXError.message("Не найдена полная версия с совпадающими названием, исполнителем и длительностью ±3 с. Проверьте подключённые сервисы.") }
        return audio
    }

    private static func bitrate(_ stream: Stream?) -> Int {
        guard let quality = stream?.quality else { return 0 }
        return quality.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.max() ?? 0
    }

    /// Called only by the foreground player, never by audio prefetch or downloads.
    func videoAlternative(_ item: Track) async -> Track? {
        if item.source == .youtube { return item }
        guard item.source == .spotify, item.duration > 0, hasYouTube else { return nil }
        let rows = await search(item.artist + " " + item.title, source: .youtube, local: []).items
        return RecordingMatch.ranked(item, among: rows).first { $0.source == .youtube }
    }
}
