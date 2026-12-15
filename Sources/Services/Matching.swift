import Foundation

/// A timeout cancels the underlying URLSession work. Parent cancellation never
/// becomes a provider failure or starts another search.
enum CatalogDeadline {
    static func run<T: Sendable>(_ seconds: Double,
                                 _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        // A shared token/ID refresh can outlive one caller. Waiting for all
        // children of a throwing task group would also wait for that refresh.
        let (events, continuation) = AsyncStream<Result<T, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let task = Task {
            do {
                try Task.checkCancellation()
                let result = try await work()
                continuation.yield(.success(result))
            } catch { continuation.yield(.failure(error)) }
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            continuation.yield(.failure(URLError(.timedOut)))
        }
        defer {
            task.cancel()
            deadline.cancel()
            continuation.finish()
        }
        var iterator = events.makeAsyncIterator()
        guard let response = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try response.get()
    }
}

enum PlaybackRoute: Sendable {
    case audio(Stream)
    case video(Track)
}

/// A value owned by a single play request. Save the remaining route BEFORE
/// calling AVPlayer, which may report an error synchronously or much later.
struct PlaybackPlan: Sendable {
    typealias Search = @Sendable (Source, String) async throws -> [Track]
    typealias Resolve = @Sendable (Track, Bool) async throws -> Stream

    private let original: Track
    private let lossless: Bool
    private let search: Search
    private let resolve: Resolve
    private var sources: [Source]
    private var candidates: [Track] = []
    private var retryCompressed: Track?
    private var preparedVK: Stream?
    private var local: Stream?
    private var failure: String?
    private var yandexFailure: String?
    private var used = Set<String>()

    init(_ item: Track, lossless: Bool, available: Set<Source>, local: Stream? = nil,
         search: @escaping Search, resolve: @escaping Resolve) {
        self.original = item
        self.lossless = lossless
        self.local = local
        self.search = search
        self.resolve = resolve
        // Honor an explicit selection. Spotify has metadata only. Never send
        // names from personal files to remote catalogues.
        var order = [Source]()
        if item.source != .local {
            if item.source != .spotify { order.append(item.source) }
            if item.duration > 0 && !item.artist.trimmed.isEmpty && !item.title.trimmed.isEmpty {
                order += [Source.yandex, .soundcloud, .youtube, .vk].filter {
                    $0 != item.source && available.contains($0)
                }
            }
        }
        sources = order
    }

    /// The preloader prepares audio only. If VK was the last resort, give a
    /// foreground YouTube match its proper place before consuming that ticket.
    mutating func usePrepared(_ stream: Stream, video: Bool) -> PlaybackRoute? {
        local = nil
        if stream.url.isFileURL { return .audio(stream) }
        let track = stream.matched ?? original
        if let position = sources.firstIndex(of: track.source) {
            let videoFirst = video && sources.prefix(position).contains(.youtube)
            sources.removeFirst(position + 1)
            if videoFirst && track.source == .vk {
                sources.insert(.youtube, at: 0)
                preparedVK = stream
                return nil
            }
        }
        used.insert(track.id)
        rememberLossless(stream, item: track)
        return .audio(stream)
    }

    private static func isVideoID(_ key: String) -> Bool {
        key.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil
    }

    private mutating func rememberLossless(_ stream: Stream, item: Track) {
        if item.source == .yandex && stream.quality.uppercased().contains("FLAC") {
            retryCompressed = item
        }
    }

    mutating func next(video: Bool) async throws -> PlaybackRoute {
        try Task.checkCancellation()
        if let stream = local {
            local = nil
            return .audio(stream)
        }
        let lookup = search
        let fetch = resolve
        let query = RecordingMatch.Identity(original).query
        while true {
            try Task.checkCancellation()
            if candidates.isEmpty && retryCompressed == nil {
                guard !sources.isEmpty else { break }
                let provider = sources.removeFirst()
                if provider == .youtube && !video { continue }
                if provider == original.source {
                    candidates = [original]
                } else {
                    do {
                        let hits = try await CatalogDeadline.run(6) { try await lookup(provider, query) }
                        let eligible = hits.filter {
                            $0.source == provider && (provider != .youtube || Self.isVideoID($0.key))
                        }
                        // A blocked video or a stale audio URL should not discard
                        // the second matching recording from this same page.
                        candidates = Array(RecordingMatch.ranked(original, among: eligible).prefix(2))
                    } catch { try Task.checkCancellation() }
                }
                continue
            }
            let compressed = retryCompressed != nil
            let item = retryCompressed ?? candidates.removeFirst()
            retryCompressed = nil
            if !compressed && !used.insert(item.id).inserted { continue }
            if item.source == .youtube {
                if video, Self.isVideoID(item.key) {
                    return .video(item)
                }
                continue
            }
            let hiFi = lossless && !compressed
            do {
                let budget: Double = item.source == .yandex ? 13 : 8
                let stream = try await CatalogDeadline.run(budget) { try await fetch(item, hiFi) }
                guard !stream.preview, SocialHTTP.safeURL(stream.url) else { continue }
                rememberLossless(stream, item: item)
                if item.id == original.id { return .audio(stream) }
                return .audio(Stream(url: stream.url, quality: item.source.name + " · " + stream.quality,
                                     headers: stream.headers, matched: item))
            } catch {
                try Task.checkCancellation()
                if item.id == original.id { failure = error.localizedDescription }
                else if item.source == .yandex && yandexFailure == nil { yandexFailure = error.localizedDescription }
            }
        }
        if let stream = preparedVK {
            preparedVK = nil
            return .audio(stream)
        }
        if original.source == .local {
            throw RXError.message("Файл недоступен. Добавьте его заново из «Файлов».")
        }
        let message = original.duration > 0
            ? "Нет доступного совпадения по основному исполнителю, названию и длительности (±\(Int(RecordingMatch.toleranceSeconds)) с)."
            : "Для подбора другой записи нужна длительность трека."
        throw RXError.message([failure, yandexFailure, message].compactMap { $0 }.joined(separator: "\n"))
    }
}

extension Catalog {
    func plan(for item: Track, lossless: Bool) async -> PlaybackPlan {
        var file: Stream?
        if let url = LocalFiles.audioURL(item), FileManager.default.fileExists(atPath: url.path) {
            file = Stream(url: url, quality: url.pathExtension.uppercased())
        }
        var available: Set<Source> = [.soundcloud, .youtube]
        if Keychain.read("yandex") != nil { available.insert(.yandex) }
        if Keychain.read("vk") != nil { available.insert(.vk) }
        return PlaybackPlan(item, lossless: lossless, available: available, local: file) { source, query in
            switch source {
            case .yandex: return try await yandex.search(query)
            case .soundcloud: return try await soundcloud.search(query)
            case .vk: return try await vk.search(query)
            case .youtube: return try await AccountIntegration.shared.youtubeSearch(query, cursor: nil).items
            case .local, .spotify: return []
            }
        } resolve: { track, quality in
            try await directStream(track, lossless: quality)
        }
    }
}
