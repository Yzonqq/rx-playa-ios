import AVFoundation
import Foundation

/// Each entry belongs to one track, quality setting and local-file revision.
/// A speculative player cannot be used to take over an external route. It never
/// receives play() or a nonzero rate while owned by the queue.
@MainActor
final class StreamPreloader {
    typealias Resolver = @Sendable (Track, Bool) async throws -> Stream

    struct Prepared {
        let stream: Stream
        let player: AVPlayer?
        let local: PrimedAudio?
    }

    private struct Key: Hashable {
        let track: Track
        let lossless: Bool
    }

    @MainActor
    private final class Slot {
        var task: Task<Stream, Error>?
        var eviction: Task<Void, Never>?
        var status: NSKeyValueObservation?
        var itemStatus: NSKeyValueObservation?
        var prepared: Prepared?
        var expires = Date.distantFuture

        deinit {
            task?.cancel()
            eviction?.cancel()
        }

        var usable: Bool {
            guard let prepared, expires > Date() else { return false }
            if prepared.stream.url.isFileURL {
                return FileManager.default.fileExists(atPath: prepared.stream.url.path)
            }
            guard let av = prepared.player, let item = av.currentItem else { return false }
            return av.status != .failed && item.status != .failed
        }

        func install(_ stream: Stream, local: PrimedAudio?, expires: Date) throws {
            self.expires = expires
            if let local {
                prepared = Prepared(stream: stream, player: nil, local: local)
                return
            }
            let av = try StreamPreloader.makePlayer(for: stream)
            av.allowsExternalPlayback = false
            av.isMuted = true
            av.currentItem?.preferredForwardBufferDuration = 8
            prepared = Prepared(stream: stream, player: av, local: nil)
            itemStatus = av.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor [weak item] in
                    guard let self, let item, self.prepared?.player?.currentItem === item,
                          item.status == .failed else { return }
                    self.discard()
                }
            }
            status = av.observe(\.status, options: [.initial, .new]) { [weak self] player, _ in
                Task { @MainActor [weak player] in
                    guard let self, let player, self.prepared?.player === player else { return }
                    if player.status == .failed {
                        self.discard()
                    } else if player.status == .readyToPlay, self.status != nil, player.rate == 0 {
                        self.status = nil
                        // AVFoundation primes the decoder and buffers media at rate zero.
                        player.preroll(atRate: 1) { _ in }
                    }
                }
            }
            if expires != .distantFuture {
                eviction = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow))) }
                    catch { return }
                    self?.discard()
                }
            }
        }

        func detach() -> Prepared? {
            status = nil
            itemStatus = nil
            eviction?.cancel()
            eviction = nil
            task?.cancel()
            task = nil
            defer { prepared = nil }
            return prepared
        }

        func discard() {
            if let player = detach()?.player {
                player.cancelPendingPrerolls()
                player.replaceCurrentItem(with: nil)
            }
        }
    }

    private let customResolver: Resolver?
    private var resolver: Resolver?
    private var order: [Key] = []
    private var slots: [Key: Slot] = [:]
    private var refreshed: Key?

    init(resolve: Resolver? = nil) { customResolver = resolve }

    static func makePlayer(for stream: Stream) throws -> AVPlayer {
        guard stream.url.isFileURL || stream.url.scheme?.lowercased() == "https" else {
            throw URLError(.unsupportedURL)
        }
        var options: [String: Any] = [:]
        for (field, value) in stream.headers {
            // Service credentials must never be copied to media hosts.
            guard field.lowercased() == "user-agent",
                  value.rangeOfCharacter(from: .newlines) == nil else {
                throw URLError(.userAuthenticationRequired)
            }
            options[AVURLAssetHTTPUserAgentKey] = value
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: stream.url, options: options))
        item.preferredPeakBitRate = 0 // Follow the best available HLS rendition.
        return AVPlayer(playerItem: item)
    }

    /// Opaque tickets can expire about a minute after issue. Explicit signed
    /// deadlines take precedence. Leave room for a slow initial range request.
    nonisolated static func deadline(for url: URL, issued: Date) -> Date {
        if url.isFileURL { return .distantFuture }
        let expiry = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .compactMap { part -> Double? in
                guard ["expires", "expire", "exp", "expires_at"].contains(part.name.lowercased()),
                      let value = part.value.flatMap(Double.init), value.isFinite else { return nil }
                let seconds = value >= 1e12 ? value / 1000 : value
                return (1e9..<1e10).contains(seconds) ? seconds : nil
            }.min()
        if let expiry { return Date(timeIntervalSince1970: expiry - 5) }
        return issued.addingTimeInterval(45)
    }

    private func provider(_ catalog: Catalog) -> Resolver {
        if let customResolver { return customResolver }
        return { track, quality in try await catalog.stream(for: track, lossless: quality) }
    }

    func schedule(_ upcoming: [Track], lossless: Bool, catalog: Catalog) {
        var keys: [Key] = []
        for track in upcoming where !keys.contains(where: { $0.track.id == track.id }) {
            keys.append(Key(track: track, lossless: lossless))
            if keys.count == 3 { break }
        }
        if keys.first != order.first { refreshed = nil }
        order = keys
        for key in Array(slots.keys) where !keys.contains(key) {
            slots.removeValue(forKey: key)?.discard()
        }
        let resolve = provider(catalog)
        resolver = resolve
        for key in keys {
            if let slot = slots[key], slot.task != nil, slot.prepared == nil || slot.usable { continue }
            prepare(key, resolve: resolve)
        }
    }

    private func prepare(_ key: Key, resolve: @escaping Resolver) {
        slots[key]?.discard()
        let slot = Slot()
        slots[key] = slot
        slot.task = Task(priority: .utility) { [weak slot] in
            do {
                try Task.checkCancellation()
                let stream = try await resolve(key.track, key.lossless)
                try Task.checkCancellation()
                let expiry = Self.deadline(for: stream.url, issued: Date())
                guard expiry > Date() else { throw URLError(.resourceUnavailable) }
                var head: PrimedAudio?
                if stream.url.isFileURL { head = try? await PrimedAudio.read(stream.url) }
                try Task.checkCancellation()
                guard let slot else { throw CancellationError() }
                try slot.install(stream, local: head, expires: expiry)
                return stream
            } catch {
                slot?.discard()
                throw error
            }
        }
    }

    /// Renew the next ticket near a natural boundary, without continuously
    /// fetching signed URLs throughout long tracks or while playback is paused.
    func resumed() { refreshed = nil }

    func approachingEnd(in seconds: Double) {
        if seconds > 15 { refreshed = nil; return }
        guard seconds > 0, let key = order.first, refreshed != key,
              let slot = slots[key], let resolver, slot.prepared?.stream.url.isFileURL != true else { return }
        guard slot.task == nil || (slot.prepared != nil &&
            (!slot.usable || slot.expires.timeIntervalSinceNow < seconds + 2)) else { return }
        refreshed = key
        prepare(key, resolve: resolver)
    }

    func stream(for track: Track, lossless: Bool, catalog: Catalog) async throws -> Stream {
        try Task.checkCancellation()
        let key = Key(track: track, lossless: lossless)
        if let slot = slots[key], let task = slot.task {
            let stream = try? await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            if slots[key] === slot {
                if let stream, slot.usable { return stream }
                slots.removeValue(forKey: key)?.discard()
            }
        }
        // A failed speculative request must not poison manual playback.
        let result = try await provider(catalog)(track, lossless)
        try Task.checkCancellation()
        guard Self.deadline(for: result.url, issued: Date()) > Date() else {
            throw URLError(.resourceUnavailable)
        }
        return result
    }

    /// Called by AudioEngine.load before it constructs a fresh player.
    func take(_ stream: Stream, track: Track) -> Prepared? {
        guard let key = order.first(where: { $0.track.id == track.id }),
              let slot = slots.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        refreshed = nil
        guard slot.usable, let prepared = slot.prepared, prepared.stream.url == stream.url,
              prepared.stream.headers == stream.headers, prepared.stream.quality == stream.quality else {
            slot.discard()
            return nil
        }
        let result = slot.detach()
        result?.player?.currentItem?.preferredForwardBufferDuration = 0
        result?.player?.isMuted = false
        return result
    }

    func cancel() {
        for slot in slots.values { slot.discard() }
        slots.removeAll()
        order.removeAll()
        resolver = nil
        refreshed = nil
    }
}
