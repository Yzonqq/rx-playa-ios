import AVFoundation
import AudioToolbox

/// AVAudioFile and the decoded head move once from a background read to the
/// main actor. The producer performs no further work on either object.
struct PrimedAudio: @unchecked Sendable {
    let file: AVAudioFile
    let head: AVAudioPCMBuffer

    static func read(_ url: URL) async throws -> PrimedAudio {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard (1...2).contains(format.channelCount), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(min(file.length, 32_768))) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try file.read(into: buffer)
        try Task.checkCancellation()
        guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return PrimedAudio(file: file, head: buffer)
    }
}

/// Local PCM route. Remote assets stay on AVPlayer so HLS can buffer and
/// change renditions without downloading the entire file first.
@MainActor
final class LocalPlayback {
    private let graph = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let equalizer = AVAudioUnitEQ(numberOfBands: 10)
    private let timePitch = AVAudioUnitTimePitch()
    private let varispeed = AVAudioUnitVarispeed()
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
    ))
    private let file: AVAudioFile
    private var head: AVAudioPCMBuffer?
    private var startFrame: AVAudioFramePosition = 0
    private var generation = UUID()
    private var playing = false
    private var configurationObserver: NSObjectProtocol?
    var onEnded: (() -> Void)?
    var onConfigurationChange: (() -> Void)?

    private var sampleRate: Double { file.processingFormat.sampleRate }
    var duration: Double { Double(file.length) / sampleRate }
    var position: Double {
        let start = Double(startFrame) / sampleRate
        guard let renderTime = node.lastRenderTime,
              let playTime = node.playerTime(forNodeTime: renderTime),
              playTime.sampleRate > 0 else { return start }
        return max(start, min(duration, start + Double(playTime.sampleTime) / playTime.sampleRate))
    }

    init(url: URL, primed: PrimedAudio? = nil) throws {
        file = try primed?.file ?? AVAudioFile(forReading: url)
        head = primed?.head
        let format = file.processingFormat
        // These are limits of the DSP path only. AVPlayer handles uncommon
        // formats and segments larger than the UInt32 AVAudioFrameCount API.
        guard format.channelCount == 1 || format.channelCount == 2,
              (8_000...192_000).contains(format.sampleRate),
              file.length > 0, file.length <= AVAudioFramePosition(UInt32.max) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let chain: [AVAudioNode] = [node, equalizer, limiter, timePitch, varispeed]
        for unit in chain { graph.attach(unit) }
        let outputs: [AVAudioNode] = Array(chain.dropFirst()) + [graph.mainMixerNode]
        for (from, to) in zip(chain, outputs) {
            graph.connect(from, to: to, format: format)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: graph, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing, !self.graph.isRunning else { return }
                self.generation = UUID()
                self.onConfigurationChange?()
            }
        }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    func configure(speed: Float, correctPitch: Bool, bands: [Float], tone: Equalizer.Tone?) {
        timePitch.rate = correctPitch ? speed : 1
        varispeed.rate = correctPitch ? 1 : speed
        timePitch.auAudioUnit.shouldBypassEffect = !correctPitch || speed == 1
        varispeed.auAudioUnit.shouldBypassEffect = correctPitch || speed == 1
        Equalizer.apply(bands, tone: tone, to: equalizer, sampleRate: sampleRate)
        let flat = (tone?.levels ?? bands).allSatisfy { abs($0) < 0.01 }
        equalizer.bypass = flat
        limiter.bypass = flat
    }

    func seek(_ seconds: Double, playing: Bool) throws {
        let token = UUID()
        generation = token
        node.stop()
        startFrame = min(file.length - 1, AVAudioFramePosition(max(0, min(seconds, duration)) * sampleRate))
        let completion: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            // stop() also completes pending segments. Only the newest can advance the queue.
            Task { @MainActor in
                guard let self, self.generation == token, self.playing, self.graph.isRunning else { return }
                self.onEnded?()
            }
        }
        var next = startFrame
        if startFrame == 0, let head {
            next = min(file.length, AVAudioFramePosition(head.frameLength))
            let bufferHandler: (@Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void)? = (next == file.length) ? completion : nil
            node.scheduleBuffer(head, at: nil, options: [], completionCallbackType: .dataPlayedBack,
                                completionHandler: bufferHandler)
        }
        head = nil
        if next < file.length {
            node.scheduleSegment(file, startingFrame: next, frameCount: AVAudioFrameCount(file.length - next),
                                 at: nil, completionCallbackType: .dataPlayedBack, completionHandler: completion)
        }
        if playing { try play() }
    }

    func play() throws {
        if !graph.isRunning { try graph.start() }
        playing = true
        node.play()
    }

    func pause() {
        playing = false
        node.pause()
        graph.pause()
    }

    func stop() {
        generation = UUID()
        playing = false
        onEnded = nil
        onConfigurationChange = nil
        node.stop()
        graph.stop()
    }
}
