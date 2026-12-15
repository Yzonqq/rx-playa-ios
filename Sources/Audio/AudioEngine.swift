import AVFoundation
import Combine
import Foundation
import UIKit

/// Use monotonic time and the rendered media position. A player can report
/// readyToPlay or even .playing while no samples reach the output.
struct PlaybackProgress {
    private var position: Double = 0
    private var lastAdvance: TimeInterval = 0
    private var advanced = false

    mutating func reset(position: Double, now: TimeInterval) {
        self.position = position
        lastAdvance = now
        advanced = false
    }

    mutating func timedOut(position: Double?, now: TimeInterval) -> Bool {
        if let position, position.isFinite, position > self.position + 0.001 {
            self.position = position
            lastAdvance = now
            advanced = true
        }
        return now - lastAdvance >= (advanced ? 18 : 12)
    }
}

/// One playback intent for UI, headphones and Control Center. A pending
/// network load is represented by isPlaying + buffering, so Pause always wins.
@MainActor
final class AudioEngine: ObservableObject {
    let preloader = StreamPreloader()
    @Published private(set) var isPlaying = false
    @Published private(set) var buffering = false
    @Published private(set) var buffered: [ClosedRange<Double>] = []
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var output = ""
    @Published private(set) var hasEqualizer = false
    @Published var speed: Float {
        didSet {
            let clamped = Self.validRate(speed)
            if speed != clamped { speed = clamped }
            UserDefaults.standard.set(speed, forKey: "audio.speed")
            applySettings()
        }
    }
    @Published var pitchCorrection: Bool {
        didSet {
            UserDefaults.standard.set(pitchCorrection, forKey: "audio.pitch")
            applySettings()
        }
    }
    @Published var bands: [Float] {
        didSet {
            let clamped = Equalizer.manual(bands)
            if bands != clamped { bands = clamped }
            UserDefaults.standard.set(bands, forKey: "audio.bands")
            applySettings()
        }
    }
    @Published var tone: Equalizer.Tone? {
        didSet {
            if let tone {
                UserDefaults.standard.set(try? JSONEncoder().encode(tone), forKey: "audio.tone")
            } else {
                UserDefaults.standard.removeObject(forKey: "audio.tone")
            }
            applySettings()
        }
    }

    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onEnded: (() -> Void)?
    var onStarted: (() -> Void)?
    var onRetry: (() -> Void)?
    var onLike: (() -> Void)?
    var onDislike: (() -> Void)?
    var onError: ((String) -> Void)?
    private(set) var wasPlayingBeforeFailure = false

    private var current: (stream: Stream, track: Track)?
    private let session = AVAudioSession.sharedInstance()
    private lazy var transport = SystemTransport(engine: self)
    private var local: LocalPlayback?
    private var player: AVPlayer?
    private var finished = false
    private var failed = false
    private var started = false
    private var pendingSeek: UUID?
    private var startPosition: Double = 0
    private var resumeAfterInterruption = false
    private var transitionID: UUID?
    private var transitionLease: ResolutionLease?
    private var clock: Task<Void, Never>?
    private var progress = PlaybackProgress()
    private var playbackID = UUID()
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var sessionObservers: [NSObjectProtocol] = []
    private var playerObservers: [NSObjectProtocol] = []
    private var observations: [NSKeyValueObservation] = []

    init() {
        let saved = UserDefaults.standard
        let rate = saved.float(forKey: "audio.speed")
        speed = Self.validRate(rate == 0 ? 1 : rate)
        pitchCorrection = saved.object(forKey: "audio.pitch") as? Bool ?? true
        let values = saved.array(forKey: "audio.bands") as? [NSNumber] ?? []
        bands = Equalizer.manual(values.map(\.floatValue))
        if let data = saved.data(forKey: "audio.tone") {
            tone = try? JSONDecoder().decode(Equalizer.Tone.self, from: data)
        }
        observeSession()
        updateOutput()
    }

    deinit {
        clock?.cancel()
        for token in sessionObservers + playerObservers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    nonisolated static func validRate(_ value: Float) -> Float {
        value.isFinite ? min(2, max(0.5, value)) : 1
    }

    func load(_ stream: Stream, track: Track, start: Double = 0, autoplay: Bool = true) {
        load(stream, track: track, start: start, autoplay: autoplay, alreadyStarted: false)
    }

    private func load(_ stream: Stream, track: Track, start: Double, autoplay: Bool, alreadyStarted: Bool) {
        transitionLease?.finish()
        transitionLease = nil
        transitionID = nil
        releaseItem()
        wasPlayingBeforeFailure = false
        started = alreadyStarted
        current = (stream, track)
        duration = track.duration.isFinite ? max(0, track.duration) : 0
        elapsed = start.isFinite ? max(0, start) : 0
        if duration > 0, elapsed >= duration { elapsed = 0 }
        do {
            try session.setCategory(.playback, mode: .default)
            if autoplay { try session.setActive(true) }
            updateOutput()
            let prepared = preloader.take(stream, track: track)
            if stream.url.isFileURL, let audio = try? LocalPlayback(url: stream.url, primed: prepared?.local) {
                local = audio
                duration = audio.duration
                audio.onEnded = { [weak self, weak audio] in
                    guard let self, let audio, self.local === audio else { return }
                    self.complete()
                }
                audio.onConfigurationChange = { [weak self, weak audio] in
                    guard let self, let audio, self.local === audio else { return }
                    self.rebuild()
                }
                hasEqualizer = true
                applySettings()
                try audio.seek(elapsed, playing: false)
            } else {
                try prepareStream(stream, prepared: prepared?.player)
            }
            transport.setTrack(track)
            if autoplay { startPlayback() }
        } catch {
            fail(error.localizedDescription, intent: autoplay)
        }
    }

    func play() {
        guard let current else { return }
        if failed {
            if !current.stream.url.isFileURL, let onRetry { onRetry(); return }
            load(current.stream, track: current.track, start: elapsed, autoplay: true, alreadyStarted: started)
            return
        }
        do {
            try session.setActive(true)
            if finished || (duration > 0 && elapsed >= duration) { seek(0) }
            startPlayback()
        } catch {
            fail(error.localizedDescription, intent: true)
        }
    }

    private func startPlayback() {
        guard !isPlaying, !failed else { return }
        startPosition = elapsed
        preloader.resumed()
        do {
            if let local {
                try local.play()
            } else if let player {
                if pendingSeek == nil, containsBufferedPosition(player, seconds: elapsed) {
                    player.playImmediately(atRate: speed)
                } else {
                    player.play()
                }
                buffering = player.timeControlStatus != .playing
            } else {
                fail("Не удалось открыть аудиопоток.", intent: true)
                return
            }
            isPlaying = true
            transport.refresh()
            startClock()
        } catch {
            // Some output routes cannot host the effects graph.
            if local != nil, let current {
                local?.stop()
                local = nil
                hasEqualizer = false
                do {
                    try prepareStream(current.stream)
                    startPlayback()
                } catch {
                    fail(error.localizedDescription, intent: true)
                }
            } else {
                fail(error.localizedDescription, intent: true)
            }
        }
    }

    func pause() {
        let token = playbackID
        resumeAfterInterruption = false
        if isPlaying { updatePosition() }
        guard token == playbackID else { return }
        player?.pause()
        local?.pause()
        isPlaying = false
        buffering = false
        clock?.cancel()
        clock = nil
        transport.refresh()
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    /// Keep a short execution window for resolving the next signed URL when
    /// a track finishes while locked. Each resolve task owns its own lease.
    func beginTransition() -> () -> Void {
        transitionLease?.finish()
        let token = UUID()
        transitionID = token
        let lease = ResolutionLease()
        transitionLease = lease
        releaseItem()
        current = nil
        elapsed = 0
        duration = 0
        transport.clear()
        return { [weak self, weak lease] in
            lease?.finish()
            guard let self, self.transitionID == token else { return }
            self.transitionID = nil
            self.transitionLease = nil
            try? self.session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func stop() {
        transitionLease?.finish()
        transitionLease = nil
        transitionID = nil
        wasPlayingBeforeFailure = false
        preloader.cancel()
        releaseItem()
        current = nil
        elapsed = 0
        duration = 0
        transport.clear()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func seek(_ seconds: Double) {
        guard current != nil, !failed, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        if duration > 0, target >= duration, isPlaying {
            complete()
            return
        }
        finished = false
        startPosition = target
        progress.reset(position: target, now: uptime)
        do {
            if let local {
                try local.seek(target, playing: isPlaying)
            } else {
                seekPlayer(target)
            }
            elapsed = target
            transport.refresh()
        } catch {
            fail(error.localizedDescription)
        }
    }

    func setLiked(_ liked: Bool) { transport.setLiked(liked) }

    private func releaseItem() {
        playbackID = UUID()
        resumeAfterInterruption = false
        clock?.cancel()
        clock = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        for token in playerObservers { NotificationCenter.default.removeObserver(token) }
        playerObservers.removeAll()
        pendingSeek = nil
        buffered = []
        if let player { StreamPreloader.release(player) }
        player = nil
        local?.stop()
        local = nil
        isPlaying = false
        buffering = false
        hasEqualizer = false
        finished = false
        failed = false
    }

    private func rebuild() {
        guard let current, !failed else { return }
        let resume = resumeAfterInterruption
        load(current.stream, track: current.track, start: elapsed, autoplay: isPlaying, alreadyStarted: started)
        resumeAfterInterruption = resume
    }

    private func applySettings() {
        local?.configure(speed: speed, correctPitch: pitchCorrection, bands: bands, tone: tone)
        if let player {
            player.currentItem?.audioTimePitchAlgorithm = pitchCorrection ? .spectral : .varispeed
            player.defaultRate = speed
            if isPlaying { player.rate = speed }
        }
        transport.refresh()
    }

    private func prepareStream(_ stream: Stream, prepared: AVPlayer? = nil) throws {
        let av = try prepared ?? StreamPreloader.makePlayer(for: stream)
        guard let item = av.currentItem else { throw URLError(.cannotDecodeContentData) }
        player = av
        av.allowsExternalPlayback = true
        applySettings()
        let center = NotificationCenter.default
        playerObservers.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, let item, self.player?.currentItem === item, self.isPlaying,
                      self.pendingSeek == nil else { return }
                self.complete()
            }
        })
        playerObservers.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self, weak item] note in
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                guard let self, let item, self.player?.currentItem === item else { return }
                self.fail(message ?? "Воспроизведение прервано")
            }
        })
        observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor in
                guard let self, let item, self.player?.currentItem === item else { return }
                if item.status == .failed {
                    self.fail(item.error?.localizedDescription ?? "Не удалось открыть аудиопоток")
                } else if item.status == .readyToPlay {
                    self.updateDuration(item)
                }
            }
        })
        observations.append(av.observe(\.status, options: [.initial, .new]) { [weak self, weak av] _, _ in
            Task { @MainActor in
                guard let self, let av, self.player === av, av.status == .failed else { return }
                self.fail(av.error?.localizedDescription ?? "Не удалось запустить плеер.")
            }
        })
        observations.append(av.observe(\.timeControlStatus, options: [.new]) { [weak self, weak av] _, _ in
            Task { @MainActor in
                guard let self, let av, self.player === av else { return }
                self.buffering = self.isPlaying && (self.pendingSeek != nil || av.timeControlStatus != .playing)
                self.transport.refresh()
            }
        })
        if elapsed > 0 { seekPlayer(elapsed) }
    }

    private func containsBufferedPosition(_ player: AVPlayer, seconds: Double) -> Bool {
        guard let item = player.currentItem, item.status == .readyToPlay else { return false }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        return item.loadedTimeRanges.contains { CMTimeRangeContainsTime($0.timeRangeValue, time: time) }
    }

    private func seekPlayer(_ seconds: Double) {
        guard let player else { return }
        let token = UUID()
        pendingSeek = token
        player.currentItem?.cancelPendingSeeks()
        let warm = containsBufferedPosition(player, seconds: seconds)
        buffering = isPlaying && !warm
        let tolerance: CMTime = warm ? .zero : CMTime(seconds: 0.05, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self, weak player] done in
            Task { @MainActor in
                guard let self, let player, self.player === player, self.pendingSeek == token else { return }
                self.pendingSeek = nil
                if done, self.isPlaying, self.containsBufferedPosition(player, seconds: seconds) {
                    player.playImmediately(atRate: self.speed)
                }
                self.buffering = self.isPlaying && player.timeControlStatus != .playing
                let position = player.currentTime().seconds
                if position.isFinite, position >= 0 {
                    self.startPosition = position
                    self.progress.reset(position: position, now: self.uptime)
                }
                self.updatePosition()
                self.transport.refresh()
            }
        }
    }

    private func startClock() {
        clock?.cancel()
        let token = playbackID
        progress.reset(position: elapsed, now: uptime)
        clock = Task { [weak self] in
            while !Task.isCancelled, self?.isPlaying == true {
                let interval = self?.started == true ? 200 : 40
                do { try await Task.sleep(for: .milliseconds(interval)) } catch { return }
                guard let self, self.isPlaying, self.playbackID == token, !Task.isCancelled else { return }
                self.updatePosition()
                guard self.isPlaying, self.playbackID == token, !Task.isCancelled else { return }
                let position = self.pendingSeek == nil ? self.elapsed : nil
                if self.progress.timedOut(position: position, now: self.uptime) {
                    self.fail(self.started ? "Аудиопоток перестал отвечать." : "Истекло время запуска аудиопотока.")
                    return
                }
            }
        }
    }

    private func updatePosition() {
        // A seek publishes its target immediately. Ignore stale decoder ticks
        // until the completion belonging to the newest gesture arrives.
        guard pendingSeek == nil else { return }
        if let local {
            elapsed = local.position
        } else if let player {
            let time = player.currentTime().seconds
            if time.isFinite, time >= 0 { elapsed = time }
            if let item = player.currentItem {
                updateDuration(item)
                let ranges = item.loadedTimeRanges.compactMap { value -> ClosedRange<Double>? in
                    let range = value.timeRangeValue
                    let start = range.start.seconds
                    let end = CMTimeRangeGetEnd(range).seconds
                    guard start.isFinite, end.isFinite, end > start else { return nil }
                    return start...end
                }
                if ranges != buffered { buffered = ranges }
            }
        }
        if isPlaying, !buffering, !failed {
            preloader.approachingEnd(in: (duration - elapsed) / Double(speed))
            if !started, elapsed > startPosition, local != nil || player?.timeControlStatus == .playing {
                started = true
                onStarted?()
            }
        }
    }

    private func updateDuration(_ item: AVPlayerItem) {
        let seconds = item.duration.seconds
        guard seconds.isFinite, seconds > 0, abs(seconds - duration) > 0.01 else { return }
        duration = seconds
        transport.refresh()
    }

    private func complete() {
        guard !finished, !failed else { return }
        let token = playbackID
        finished = true
        pause()
        guard token == playbackID else { return }
        if duration > 0 { elapsed = duration }
        transport.refresh()
        onEnded?()
    }

    private func fail(_ message: String, intent: Bool? = nil) {
        guard !failed, !finished else { return }
        wasPlayingBeforeFailure = intent ?? isPlaying
        // Release the active item before notifying Player. An onError
        // handler may synchronously load the next source for this recording.
        // Preserve the last position, playback intent and unrelated buffers.
        releaseItem()
        failed = true
        transport.refresh()
        onError?(message)
    }

    private func updateOutput() {
        output = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        if output.isEmpty { output = "iPhone" }
    }

    private func observeSession() {
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.preloader.cancel() }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let flags = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    let playing = self.isPlaying
                    self.pause()
                    self.resumeAfterInterruption = playing
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    let resume = self.resumeAfterInterruption
                    self.resumeAfterInterruption = false
                    if resume, AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume) {
                        self.play()
                    }
                }
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor in
                self?.updateOutput()
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    self?.pause()
                }
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.preloader.cancel(); self?.pause(); self?.rebuild() }
        })
    }
}

@MainActor
private final class ResolutionLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "RX Playa · Next track") { [weak self] in
            Task { @MainActor in self?.finish() }
        }
    }

    func finish() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }

    deinit {
        let pending = identifier
        guard pending != .invalid else { return }
        Task { @MainActor in UIApplication.shared.endBackgroundTask(pending) }
    }
}
