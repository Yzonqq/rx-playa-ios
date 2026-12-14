import Foundation
import ImageIO
import MediaPlayer
import UIKit

@MainActor
final class SystemTransport {
    private let commands = MPRemoteCommandCenter.shared()
    private let center = MPNowPlayingInfoCenter.default()
    private var handlers: [(MPRemoteCommand, Any)] = []
    private var artworkTask: Task<Void, Never>?
    private var info: [String: Any] = [:]
    private var itemID: String?
    private weak var engine: AudioEngine?

    init(engine: AudioEngine) {
        self.engine = engine
        bind(commands.playCommand) { $0.play() }
        bind(commands.pauseCommand) { $0.pause() }
        bind(commands.togglePlayPauseCommand) { $0.toggle() }
        bind(commands.stopCommand) { $0.pause(); $0.seek(0) }
        bind(commands.previousTrackCommand) { $0.onPrevious?() }
        bind(commands.nextTrackCommand) { $0.onNext?() }
        bind(commands.likeCommand) { $0.onLike?() }
        bind(commands.dislikeCommand) { $0.onDislike?() }
        commands.likeCommand.localizedTitle = "Любимое"
        commands.dislikeCommand.localizedTitle = "Не нравится"
        let seek = commands.changePlaybackPositionCommand
        let target = seek.addTarget { [weak engine] event in
            guard let change = event as? MPChangePlaybackPositionCommandEvent,
                  let engine else { return .commandFailed }
            let seconds = change.positionTime
            Task { @MainActor in engine.seek(seconds) }
            return .success
        }
        handlers.append((seek, target))
        enable(false)
    }

    private func bind(_ command: MPRemoteCommand, _ action: @escaping @MainActor (AudioEngine) -> Void) {
        let target = command.addTarget { [weak engine] _ in
            guard let engine else { return .noActionableNowPlayingItem }
            Task { @MainActor in action(engine) }
            return .success
        }
        handlers.append((command, target))
    }

    private func enable(_ enabled: Bool) {
        for (command, _) in handlers { command.isEnabled = enabled }
        commands.likeCommand.isEnabled = enabled && engine?.onLike != nil
        commands.dislikeCommand.isEnabled = enabled && engine?.onDislike != nil
    }

    deinit {
        artworkTask?.cancel()
        for (command, token) in handlers { command.removeTarget(token) }
    }

    func setLiked(_ liked: Bool) {
        commands.likeCommand.isActive = liked
    }

    func clear() {
        artworkTask?.cancel()
        itemID = nil
        info = [:]
        center.nowPlayingInfo = nil
        enable(false)
    }

    func setTrack(_ track: Track) {
        artworkTask?.cancel()
        itemID = track.id
        enable(true)
        info = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPNowPlayingInfoPropertyExternalContentIdentifier: track.id,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false
        ]
        refresh()
        guard let url = LocalFiles.coverURL(track) else { return }
        artworkTask = Task { [weak self] in
            guard let image = await Self.fetchArtwork(url), !Task.isCancelled,
                  let self, self.itemID == track.id else { return }
            self.info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.refresh()
        }
    }

    nonisolated private static func fetchArtwork(_ url: URL) async -> UIImage? {
        do {
            if url.isFileURL { return thumbnail(at: url) }
            guard url.scheme?.lowercased() == "https" else { return nil }
            let (temporary, response) = try await URLSession.shared.download(from: url)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return thumbnail(at: temporary)
        } catch { return nil }
    }

    /// Decode directly into the lock screen's thumbnail instead of inflating
    /// a full-resolution image and a second copy in memory.
    nonisolated private static func thumbnail(at url: URL) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 840
        ]
        guard !Task.isCancelled,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 12 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// The system interpolates elapsed time using the rate. Only publish on
    /// transport changes, seeks or artwork/metadata updates.
    func refresh() {
        guard itemID != nil, let engine else { return }
        info[MPMediaItemPropertyPlaybackDuration] = engine.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = engine.elapsed
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = engine.speed
        info[MPNowPlayingInfoPropertyPlaybackRate] = engine.isPlaying && !engine.buffering ? engine.speed : 0
        commands.changePlaybackPositionCommand.isEnabled = engine.duration > 0
        center.nowPlayingInfo = info
    }
}
