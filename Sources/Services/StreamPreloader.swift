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
        var task: Task<Void, Never>?
        var eviction: Task<Void, Never>?
        var status: NSKeyValueObservation?
        var itemStatus: NSKeyValueObservation?
        var prepared: Prepared?
        var expires = Date.distantFuture
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var inUse: Bool { !waiters.isEmpty }

        deinit {
            task?.cancel()
            eviction?.cancel()
            for waiter in waiters.values { waiter.resume() }
        }

        /// A foreground skip detaches just its own waiter. A different caller
        /// may still need the same pending queue entry. Never block playback
        /// on an uncooperative provider or a slow cloud-file read.
        func wait(upTo timeout: Duration) async throws {
            guard task != nil else { return }
            let id = UUID()
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.waiters.removeValue(forKey: id)?.resume()
            }
            defer { timer.cancel() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || self.task == nil { waiter.resume() }
                    else { self.waiters[id] = waiter }
                }
            } onCancel: { [weak self] in
                Task { @MainActor in self?.waiters.removeValue(forKey: id)?.resume() }
            }
            try Task.checkCancellation()
        }

        func resolved() {
            task = nil
            while let (_, waiter) = waiters.popFirst() { waiter.resume() }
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
            eviction?.cancel()
            eviction = nil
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
            status?.invalidate()
            itemStatus?.invalidate()
            status = nil
            itemStatus = nil
            eviction?.cancel()
            eviction = nil
            task?.cancel()
            resolved()
            defer { prepared = nil }
            return prepared
        }

        func discard() {
            if let player = detach()?.player { StreamPreloader.release(player) }
        }
    }

    private let customResolver: Resolver?
    private var resolver: Resolver?
    private var order: [Key] = []
    private var slots: [Key: Slot] = [:]
    private var refreshed: Key?

    private let waitLimit: Duration

    init(waitLimit: Duration = .milliseconds(2_500), resolve: Resolver? = nil) {
        self.waitLimit = waitLimit
        customResolver = resolve
    }

    static func release(_ player: AVPlayer) {
        player.pause()
        player.cancelPendingPrerolls()
        let item = player.currentItem
        item?.cancelPendingSeeks()
        (item as? ReferencedAudioItem)?.cancelRangeLoads()
        item?.asset.cancelLoading()
        player.replaceCurrentItem(with: nil)
    }

    static func makePlayer(for stream: Stream) throws -> AVPlayer {
        guard stream.url.isFileURL || stream.url.scheme?.lowercased() == "https" else {
            throw URLError(.unsupportedURL)
        }
        let headers = try MediaHeaders(stream.headers)
        if !stream.url.isFileURL { _ = try headers.request(for: stream.url) }
        let item: AVPlayerItem
        if headers.referer != nil {
            // HLS segment requests must stay with AVFoundation. Our HLS
            // providers use signed URLs or User-Agent, never a Referer.
            guard !stream.url.isFileURL, !["m3u", "m3u8"].contains(stream.url.pathExtension.lowercased()),
                  !stream.quality.uppercased().contains("HLS") else { throw URLError(.unsupportedURL) }
            item = try ReferencedAudioItem(url: stream.url, headers: headers)
        } else {
            item = AVPlayerItem(asset: AVURLAsset(url: stream.url, options: headers.assetOptions))
        }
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
            if let slot = slots[key], slot.task != nil || slot.usable { continue }
            prepare(key, resolve: resolve)
        }
    }

    private func prepare(_ key: Key, resolve: @escaping Resolver) {
        slots[key]?.discard()
        let slot = Slot()
        slots[key] = slot
        slot.eviction = Task { [weak slot] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            if slot?.task != nil { slot?.discard() }
        }
        slot.task = Task(priority: .utility) { [weak slot] in
            do {
                try Task.checkCancellation()
                let issued = Date()
                let stream = try await resolve(key.track, key.lossless)
                try Task.checkCancellation()
                let expiry = Self.deadline(for: stream.url, issued: issued)
                guard expiry > Date() else { throw URLError(.resourceUnavailable) }
                var head: PrimedAudio?
                if stream.url.isFileURL { head = try? await PrimedAudio.read(stream.url) }
                try Task.checkCancellation()
                guard let slot else { throw CancellationError() }
                try slot.install(stream, local: head, expires: expiry)
                slot.resolved()
            } catch {
                slot?.discard()
            }
        }
    }

    func resumed() { refreshed = nil }

    /// Renew the next ticket near a natural boundary, without continuously
    /// fetching signed URLs throughout long tracks or while playback is paused.
    func approachingEnd(in seconds: Double) {
        if seconds > 15 { refreshed = nil; return }
        guard seconds > 0, let key = order.first, refreshed != key,
              let slot = slots[key], let resolver, slot.prepared?.stream.url.isFileURL != true else { return }
        guard slot.task == nil, !slot.usable || slot.expires.timeIntervalSinceNow < seconds + 2 else { return }
        refreshed = key
        prepare(key, resolve: resolver)
    }

    func cachedStream(for track: Track, lossless: Bool) async throws -> Stream? {
        try Task.checkCancellation()
        let key = Key(track: track, lossless: lossless)
        guard let slot = slots[key] else { return nil }
        try await slot.wait(upTo: waitLimit)
        try Task.checkCancellation()
        guard slots[key] === slot else { return nil }
        guard slot.usable else {
            if !slot.inUse { slots.removeValue(forKey: key)?.discard() }
            return nil
        }
        return slot.prepared?.stream
    }

    func stream(for track: Track, lossless: Bool, catalog: Catalog) async throws -> Stream {
        if let cached = try await cachedStream(for: track, lossless: lossless) { return cached }
        // A failed speculative request must not poison manual playback.
        try Task.checkCancellation()
        let issued = Date()
        let result = try await provider(catalog)(track, lossless)
        try Task.checkCancellation()
        guard Self.deadline(for: result.url, issued: issued) > Date() else {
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
              prepared.stream.headers == stream.headers, prepared.stream.quality == stream.quality,
              prepared.stream.matched?.id == stream.matched?.id else {
            slot.discard()
            return nil
        }
        let result = slot.detach()
        result?.player?.cancelPendingPrerolls()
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
