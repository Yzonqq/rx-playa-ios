import Combine
import SwiftUI

enum LoopMode: Int, CaseIterable {
    case off, all, one
    var next: LoopMode { Self(rawValue: (rawValue + 1) % 3) ?? .off }
}

@MainActor
final class Player: ObservableObject {
    let audio = AudioEngine()
    let catalog = Catalog()
    private let writer = LibraryWriter()
    private var revision = 0
    private var saveEnabled = true
    private var queueBackup: [Track]?
    private var resolveTask: Task<Void, Never>?
    private var playbackPlan: PlaybackPlan?
    private var recordedStart = false
    private(set) var requestID = UUID()
    private var refillTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var lyricTask: Task<Void, Never>?
    private let lyrics = LyricsStore()
    private var waitingForNext = false
    private var personal = false
    private var sessionHistory = [Track]()
    private var anchor: Track?
    private var playingInWave: Track?
    private var feedbackTask: Task<Void, Never>?
    private var accountEpoch = UUID()
    private var resetStation = false
    private var unavailable = Set<String>()
    private var cacheQueue = [(Track, Stream)]()
    private var cacheEpoch = UUID()
    private var cacheTask: Task<Void, Never>?
    @Published private(set) var cacheNotice: String?

    @Published private(set) var wavePreferences = WavePreferences.load()
    @Published private(set) var waveNotice: String?
    @Published private(set) var resolvedTrack: Track?
    @Published var videoItem: Track?
    @Published private(set) var rebuildingWave = false

    @Published var library: Library { didSet { save() } }
    @Published var queue: [Track] = []
    @Published var index = 0
    @Published var mode: LoopMode = .off
    @Published var shuffled = false
    @Published var wave = false
    @Published private(set) var startingWave = false
    @Published var loading = false
    @Published var streamingQuality = ""
    @Published var downloaded = Set<String>()
    @Published var message: String?
    @Published var timerDeadline: Date?
    @Published var sleepAfterTrack = false
    @Published var lyric: LyricsResult?
    @Published var lyricLoading = false
    @Published var lyricProvider: LyricProvider? = UserDefaults.standard.string(forKey: "lyrics.provider")
        .flatMap(LyricProvider.init(rawValue:)) {
        didSet {
            UserDefaults.standard.set(lyricProvider?.rawValue, forKey: "lyrics.provider")
            refreshLyrics()
        }
    }
    @Published var showPlayer = false
    @Published var selectedForList: Track?
    @Published var accounts = [Source: String]() {
        didSet {
            if oldValue[.yandex] != accounts[.yandex] {
                accountEpoch = UUID()
                feedbackTask?.cancel()
                playingInWave = nil
                resetStation = true
            }
            audio.preloader.cancel()
        }
    }
    @Published var chart: [Track] = []
    @Published var chartError: String?
    @Published var fetchingChart = false

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var lossless: Bool { UserDefaults.standard.object(forKey: "lossless") as? Bool ?? true }
    private var memory: Int { UserDefaults.standard.object(forKey: "waveMemory") as? Int ?? 75 }
    private var threshold: Int { UserDefaults.standard.object(forKey: "waveThreshold") as? Int ?? 5 }

    #if DEBUG
    init(preview: Library) {
        library = preview
        saveEnabled = false
        queue = preview.lastQueue
        index = queue.indices.contains(preview.lastIndex) ? preview.lastIndex : 0
    }
    #endif

    init() {
        var problem: String?
        do { library = try Library.read() }
        catch {
            library = Library()
            problem = "Не удалось открыть библиотеку. Исходный файл сохранён, запись приостановлена."
        }
        if let problem { saveEnabled = false; message = problem }
        queue = library.lastQueue
        index = queue.indices.contains(library.lastIndex) ? library.lastIndex : 0
        for source in Source.allCases where source != .local && !source.referenceOnly && Keychain.read(source.rawValue) != nil {
            accounts[source] = "Подключено"
        }
        audio.onStarted = { [weak self] in self?.didStart() }
        audio.onRetry = { [weak self] in
            guard let self else { return }
            self.jump(self.index, start: self.audio.elapsed)
        }
        audio.onNext = { [weak self] in self?.next() }
        audio.onPrevious = { [weak self] in self?.previous() }
        audio.onEnded = { [weak self] in self?.next(ended: true) }
        audio.onLike = { [weak self] in if let t = self?.current { self?.toggleLike(t) } }
        audio.onDislike = { [weak self] in if let t = self?.current { self?.dislike(t) } }
        audio.onError = { [weak self] reason in
            guard let self, self.activeStream != nil, let item = self.current else { return }
            self.resolve(item, start: self.audio.elapsed, autoplay: self.audio.wasPlayingBeforeFailure,
                         previous: self.playbackPlan, failure: reason)
        }
    }

    private func save() {
        guard saveEnabled else { return }
        revision += 1
        let version = revision
        let value = library
        Task {
            do { try await writer.save(value, revision: version) }
            catch { message = "Ошибка сохранения библиотеки. " + error.localizedDescription }
        }
    }

    private func snapshot() {
        var copy = library
        copy.lastIndex = index
        copy.lastQueue = queue
        library = copy
        prepareUpcoming()
    }

    func loadChart() async {
        guard !fetchingChart, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        fetchingChart = true
        chartError = nil
        defer { fetchingChart = false }
        do { chart = try await catalog.yandex.chart() }
        catch { if !Task.isCancelled { chartError = error.localizedDescription } }
    }

    func play(_ rows: [Track], from position: Int = 0, radio: Bool = false, personal: Bool = false,
              start: Double = 0, autoplay: Bool = true) {
        guard rows.indices.contains(position) else { return }
        stopWave()
        resetStation = radio
        queue = rows
        shuffled = false
        queueBackup = nil
        wave = radio
        self.personal = personal
        anchor = radio ? rows[position] : nil
        jump(position, start: start, autoplay: autoplay)
    }

    func jump(_ position: Int, start: Double = 0, autoplay: Bool = true) {
        guard queue.indices.contains(position) else { return }
        finishPlaying(.skipped)
        index = position
        waitingForNext = false
        recordedStart = false
        resolve(queue[position], start: start, autoplay: autoplay)
        refreshLyrics()
        snapshot()
        refillIfNeeded()
    }

    private func resolve(_ item: Track, start: Double, autoplay: Bool,
                         previous: PlaybackPlan? = nil, failure: String? = nil) {
        resolveTask?.cancel()
        let ticket = UUID()
        requestID = ticket
        videoItem = nil
        resolvedTrack = nil
        activeStream = nil
        playbackPlan = nil
        streamingQuality = ""
        loading = true
        let finishTransition = audio.beginTransition()
        let preferred = library.files.first { $0.id == item.id } ?? item
        let quality = lossless
        resolveTask = Task {
            defer {
                finishTransition()
                if ticket == requestID { loading = false; resolveTask = nil }
            }
            do {
                var plan: PlaybackPlan
                var cached: PlaybackRoute?
                if let previous {
                    plan = previous
                } else {
                    plan = await catalog.plan(for: preferred, lossless: quality)
                    if let stream = try await audio.preloader.cachedStream(for: preferred, lossless: quality) {
                        cached = plan.usePrepared(stream, video: autoplay && UIApplication.shared.applicationState == .active)
                    }
                }
                try Task.checkCancellation()
                var route: PlaybackRoute
                if let cached { route = cached }
                else { route = try await plan.next(video: autoplay && UIApplication.shared.applicationState == .active) }
                if case .video = route, UIApplication.shared.applicationState != .active {
                    route = try await plan.next(video: false)
                }
                try Task.checkCancellation()
                guard ticket == requestID, current?.id == item.id else { return }
                playbackPlan = plan
                switch route {
                case .video(let video):
                    resolvedTrack = video
                    videoItem = video
                    prepareUpcoming(force: true)
                case .audio(let stream):
                    resolvedTrack = stream.matched
                    streamingQuality = stream.quality
                    activeStream = stream
                    audio.load(stream, track: item, start: start, autoplay: autoplay)
                    guard ticket == requestID else { return }
                    audio.setLiked(liked(item))
                    prepareUpcoming(force: true)
                }
            } catch {
                guard !Task.isCancelled, ticket == requestID, current?.id == item.id else { return }
                handleFailure([failure, error.localizedDescription].compactMap { $0 }.joined(separator: " "))
            }
        }
    }

    func videoEvent(_ event: VideoEvent, id: String, request: UUID) {
        guard request == requestID, videoItem?.id == id, let item = current else { return }
        switch event {
        case .playing: didStart()
        case .ended:
            videoItem = nil
            next(ended: true)
        case .failed:
            guard let plan = playbackPlan else { return }
            resolve(item, start: 0, autoplay: true, previous: plan, failure: "YouTube не запустил запись.")
        }
    }

    private var activeStream: Stream?

    func prepareUpcoming(force: Bool = false) {
        guard force || !loading else { return }
        guard current != nil else { audio.preloader.cancel(); return }
        var seen = Set<String>()
        var saved = [Track]()
        for item in queue.dropFirst(index + 1) where item.source != .youtube && seen.insert(item.id).inserted {
            saved.append(library.files.first { $0.id == item.id } ?? item)
            if saved.count == 3 { break }
        }
        audio.preloader.schedule(saved, lossless: lossless, catalog: catalog)
    }

    private func didStart() {
        guard let item = current, !recordedStart else { return }
        recordedStart = true
        unavailable.removeAll()
        if wave && !startingWave {
            playingInWave = item
            report(.started, item: item)
        }
        if UserDefaults.standard.object(forKey: "saveHistory") as? Bool ?? true {
            library.record(item)
        }
        sessionHistory = Array(([item] + sessionHistory).unique().prefix(500))
        if let media = activeStream, media.cacheable, item.localFile == nil,
           UserDefaults.standard.object(forKey: "cachePlayed") as? Bool ?? true {
            cachePlaying(item, media: media)
        }
    }

    private func handleFailure(_ reason: String) {
        audio.preloader.cancel()
        guard wave, !startingWave, let item = current else { message = reason; return }
        waveNotice = reason
        if unavailable.insert(item.id).inserted {
            // A missing recording should not trap a radio listener on one song.
            next()
        } else {
            stopWave()
            message = reason
        }
    }

    private func finishPlaying(_ event: WaveFeedback) {
        guard let playing = playingInWave else { return }
        playingInWave = nil
        report(event, item: playing, seconds: audio.elapsed)
    }

    private func report(_ event: WaveFeedback, item: Track, seconds: Double = 0) {
        guard item.source == .yandex, accounts[.yandex] != nil else { return }
        if event.ratingPath != nil && !wavePreferences.syncRatings { return }
        let previous = feedbackTask
        let epoch = accountEpoch
        let inWave = wave
        feedbackTask = Task { [weak self] in
            await previous?.value
            guard let self, epoch == self.accountEpoch, !Task.isCancelled else { return }
            do {
                try await self.catalog.yandex.feedback(event, track: item, seconds: seconds, inWave: inWave)
            } catch {
                guard !Task.isCancelled, epoch == self.accountEpoch else { return }
                if event.ratingPath != nil { self.message = "Оценка изменена только на iPhone. " + error.localizedDescription }
                else { self.waveNotice = "Не удалось отправить событие станции. " + error.localizedDescription }
            }
        }
    }



    func toggle() {
        guard current != nil else { return }
        if loading { resolveTask?.cancel(); audio.preloader.cancel(); loading = false }
        else if streamingQuality.isEmpty { jump(index, start: audio.elapsed) }
        else { audio.toggle() }
    }

    func next(ended: Bool = false) {
        finishPlaying(ended ? .finished : .skipped)
        if ended && sleepAfterTrack {
            setSleep(minutes: nil)
            audio.pause()
            audio.seek(0)
            return
        }
        if ended && mode == .one { jump(index) }
        else if queue.indices.contains(index + 1) { jump(index + 1) }
        else if wave {
            if !ended { audio.pause() }
            waitingForNext = true
            refillIfNeeded()
        } else if mode == .all && !queue.isEmpty { jump(0) }
        else { audio.pause(); audio.seek(0) }
    }

    func previous() {
        if audio.elapsed > 4 || index == 0 { audio.seek(0) }
        else { jump(index - 1) }
    }

    func enqueue(_ track: Track, next: Bool) {
        if queue.isEmpty { play([track]); return }
        queue.insert(track, at: next ? index + 1 : queue.count)
        if var original = queueBackup {
            let at = original.firstIndex(where: { $0.id == current?.id }) ?? 0
            original.insert(track, at: next ? min(at + 1, original.count) : original.count)
            queueBackup = original
        }
        snapshot()
    }

    func editUpcoming(remove: IndexSet? = nil, move: (IndexSet, Int)? = nil) {
        let start = min(index + 1, queue.count)
        var rest = Array(queue.dropFirst(start))
        if let remove { rest.remove(atOffsets: remove) }
        if let move { rest.move(fromOffsets: move.0, toOffset: move.1) }
        queue = Array(queue.prefix(start)) + rest
        shuffled = false
        queueBackup = nil
        snapshot()
        refillIfNeeded()
    }

    func shuffle() {
        guard let item = current else { return }
        if let original = queueBackup, let old = original.firstIndex(where: { $0.id == item.id }) {
            queue = original
            index = old
            queueBackup = nil
            shuffled = false
        } else {
            queueBackup = queue
            queue = Array(queue.prefix(index + 1)) + queue.dropFirst(index + 1).shuffled()
            shuffled = true
        }
        snapshot()
    }

    func toggleWave() {
        if wave { stopWave(); return }
        guard let current else { startWave(); return }
        personal = true
        anchor = current
        resetStation = true
        wave = true
        refillIfNeeded()
    }

    private var waveHistory: [Track] { (sessionHistory + library.recent).unique() }

    func stopWave() {
        finishPlaying(.skipped)
        refillTask?.cancel()
        refillTask = nil
        waitingForNext = false
        startingWave = false
        rebuildingWave = false
        wave = false
        personal = false
        anchor = nil
        waveNotice = nil
        unavailable.removeAll()
    }

    private func playable(_ tracks: [Track]) -> [Track] {
        let saved = Dictionary(library.files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return tracks.compactMap { track in
            guard !unavailable.contains(track.id) else { return nil }
            if let local = saved[track.id] { return local }
            if accounts[track.source] != nil || track.source == .soundcloud ||
                (track.source == .spotify && track.duration > 0) { return track }
            return nil
        }
    }

    func playOrPauseWave() {
        if startingWave { stopWave() }
        else if wave && current != nil { toggle() }
        else { startWave() }
    }

    func startWave(_ track: Track? = nil) {
        if let track {
            if current?.id == track.id && !streamingQuality.isEmpty {
                stopWave()
                anchor = track
                wave = true
                resetStation = true
                rebuildStation()
                if !audio.isPlaying { audio.toggle() }
            } else {
                play([track], radio: true)
            }
            return
        }
        stopWave()
        resetStation = true
        wave = true
        startingWave = true
        personal = true
        refillIfNeeded()
    }

    func updateWavePreferences(_ prefs: WavePreferences) {
        let original = wavePreferences
        guard prefs != original else { return }
        prefs.save()
        wavePreferences = prefs
        guard wave, original.moodEnergy != prefs.moodEnergy || original.diversity != prefs.diversity ||
              original.language != prefs.language else { return }
        rebuildStation()
    }

    /// Keep the current sound and already played history. The old future, including
    /// any speculative players, no longer represents the selected station.
    private func rebuildStation() {
        refillTask?.cancel()
        refillTask = nil
        waveNotice = nil
        unavailable.removeAll()
        if !startingWave {
            queue = Array(queue.prefix(index + 1))
            queueBackup = nil
            shuffled = false
            audio.preloader.cancel()
            snapshot()
        }
        refillIfNeeded()
    }

    private func refillIfNeeded() {
        guard wave, refillTask == nil, startingWave || waitingForNext ||
              queue.count - index - 1 <= max(3, threshold) else { return }
        let initial = startingWave
        let pool = playable(library.favorites + library.recent + library.files + library.lists.flatMap(\.items) + chart).unique()
        let seed = initial ? nil : (personal ? current : (anchor ?? current))
        let resetting = resetStation
        rebuildingWave = true
        refillTask = Task {
            if resetting { await feedbackTask?.value }
            guard !Task.isCancelled else { return }
            let options = await catalog.recommendations(
                seed: seed, personal: personal, preferences: wavePreferences,
                useYandex: accounts[.yandex] != nil, pool: pool, library: library,
                chart: chart, reset: resetting
            )
            guard !Task.isCancelled, wave else { return }
            resetStation = false
            if let notice = options.notice { waveNotice = notice }
            let pending = initial ? [] : Array(queue.dropFirst(index))
            let rows = playable(options.tracks)
            let batch = WavePlan.refill(rows, denied: library.disliked, queued: pending,
                                        history: waveHistory, memory: memory, preserveOrder: options.fromRotor)
            refillTask = nil
            rebuildingWave = false
            if batch.isEmpty {
                if !initial && !waitingForNext {
                    if pending.count == 1 { waveNotice = options.notice ?? "Нет новых треков с такими настройками." }
                    return
                }
                let reason = options.notice ?? waveNotice
                stopWave()
                message = reason ?? "Нет доступных записей для этой волны. Попробуйте изменить настройки либо добавить музыку."
                return
            }
            if initial {
                startingWave = false
                queue = batch
                shuffled = false
                queueBackup = nil
                anchor = batch.first
                jump(0)
            } else {
                queue.append(contentsOf: batch)
                queueBackup?.append(contentsOf: batch)
                if index > 200 && !shuffled {
                    let drop = index - 100
                    queue.removeFirst(drop)
                    index -= drop
                }
                snapshot()
                if waitingForNext { next() }
            }
        }
    }



    func reloadLyrics() { refreshLyrics(visible: true, reload: true) }

    func refreshLyrics(visible: Bool = false, reload: Bool = false) {
        let previous = lyricTask
        previous?.cancel()
        guard let track = current else { lyric = nil; lyricLoading = false; return }
        let selection = lyricProvider
        lyric = lyrics.cached(track, only: selection)
        let automatic = UserDefaults.standard.object(forKey: "prefetchLyrics") as? Bool ?? true
        guard reload || (lyric == nil && (visible || automatic)) else {
            lyricLoading = false
            return
        }
        lyricLoading = true
        lyricTask = Task {
            // Wait for cancelled URLSession children to finish before spending the next four slots.
            await previous?.value
            guard !Task.isCancelled else { return }
            let value = await lyrics.lookup(track, only: selection, reload: reload)
            guard !Task.isCancelled, current?.id == track.id else { return }
            if let value { lyric = value }
            lyricLoading = false
        }
    }

    func liked(_ item: Track) -> Bool { library.favorites.contains { $0.id == item.id } }

    func toggleLike(_ item: Track) {
        let add = !liked(item)
        if add {
            if library.disliked.contains(where: { $0.id == item.id }) { report(.undislike, item: item) }
            library.addLikes([item])
        }
        else { library.favorites.removeAll { $0.id == item.id } }
        report(add ? .like : .unlike, item: item)
        if current?.id == item.id { audio.setLiked(add) }
        if item.source == .soundcloud && accounts[.soundcloud] != nil {
            Task {
                do { try await catalog.soundcloud.setLiked(item, liked: add) }
                catch { message = "Изменено только на iPhone. " + error.localizedDescription }
            }
        }
    }

    func undoDislike(_ item: Track) {
        let removed = library.disliked.filter { !$0.signatures.isDisjoint(with: item.signatures) }
        library.disliked.removeAll { !$0.signatures.isDisjoint(with: item.signatures) }
        for song in removed { report(.undislike, item: song) }
        refillIfNeeded()
    }

    func dislike(_ item: Track) {
        if liked(item) { report(.unlike, item: item) }
        report(.dislike, item: item)
        library.block(item)
        if wave {
            let rest = queue.dropFirst(index + 1).filter { $0.signatures.isDisjoint(with: item.signatures) }
            queue = Array(queue.prefix(index + 1)) + rest
            queueBackup = nil
            shuffled = false
            snapshot()
        }
        if current?.id == item.id { audio.setLiked(false); audio.pause(); next() }
    }

    func setSleep(minutes: Int?, atEnd: Bool = false) {
        timerTask?.cancel()
        sleepAfterTrack = atEnd
        timerDeadline = nil
        guard let minutes else { return }
        timerDeadline = Date().addingTimeInterval(Double(minutes * 60))
        timerTask = Task {
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            audio.pause()
            timerDeadline = nil
        }
    }

    private func cachePlaying(_ item: Track, media: Stream) {
        guard !downloaded.contains(item.id), !cacheQueue.contains(where: { $0.0.id == item.id }) else { return }
        cacheQueue.append((item, media))
        guard cacheTask == nil else { return }
        // One disk writer for auto-caching, independent of the three playback buffers.
        let epoch = cacheEpoch
        cacheTask = Task {
            defer { if cacheEpoch == epoch { cacheTask = nil } }
            while !Task.isCancelled, !cacheQueue.isEmpty {
                let (track, stream) = cacheQueue.removeFirst()
                await download(track, automatic: true, resolved: stream)
            }
        }
    }

    func stopCaching() {
        cacheQueue.removeAll()
        cacheEpoch = UUID()
        cacheTask?.cancel()
        cacheTask = nil
    }

    func clearAutomaticCopies() {
        stopCaching()
        let ids = library.automaticCopies ?? []
        let protected = Set(library.files.filter { !ids.contains($0.id) }.compactMap(\.localFile))
        var removed = Set<String>()
        cacheNotice = nil
        for item in library.files where ids.contains(item.id) && item.source != .local {
            do {
                if let path = item.localFile, !protected.contains(path) { try LocalFiles.remove(item) }
                removed.insert(item.id)
            } catch { cacheNotice = error.localizedDescription }
        }
        guard !removed.isEmpty else { return }
        var copy = library
        copy.files.removeAll { removed.contains($0.id) }
        copy.automaticCopies?.subtract(removed)
        func remote(_ track: Track) -> Track {
            guard removed.contains(track.id) else { return track }
            var value = track
            value.localFile = nil
            value.localCover = nil
            return value
        }
        copy.favorites = copy.favorites.map(remote)
        copy.recent = copy.recent.map(remote)
        for i in copy.lists.indices { copy.lists[i].items = copy.lists[i].items.map(remote) }
        queue = queue.map(remote)
        queueBackup = queueBackup?.map(remote)
        copy.lastQueue = queue
        library = copy
        prepareUpcoming()
    }

    func keepOffline(_ item: Track) {
        library.automaticCopies?.remove(item.id)
    }

    func download(_ item: Track, automatic: Bool = false, resolved: Stream? = nil) async {
        if !automatic && library.automaticCopies?.contains(item.id) == true { keepOffline(item); return }
        guard item.localFile == nil, !library.files.contains(where: { $0.id == item.id }), downloaded.insert(item.id).inserted else { return }
        defer { downloaded.remove(item.id) }
        do {
            let quality = UserDefaults.standard.object(forKey: "downloadLossless") as? Bool ?? true
            let saved = try await catalog.download(item, lossless: quality, resolved: resolved)
            if Task.isCancelled {
                if !library.files.contains(where: { $0.localFile == saved.localFile }) { try? LocalFiles.remove(saved) }
                return
            }
            var copy = library
            copy.files.insert(saved, at: 0)
            if automatic {
                var ids = copy.automaticCopies ?? []
                ids.insert(saved.id)
                copy.automaticCopies = ids
                cacheNotice = nil
            }
            copy.replace(saved)
            library = copy
            queue = queue.map { $0.id == saved.id ? saved : $0 }
            queueBackup = queueBackup?.map { $0.id == saved.id ? saved : $0 }
            prepareUpcoming()
        } catch {
            if Task.isCancelled { return }
            if automatic { cacheNotice = error.localizedDescription }
            else { message = error.localizedDescription }
        }
    }

    func removeCopy(_ item: Track) {
        do {
            if !library.files.contains(where: { $0.id != item.id && $0.localFile == item.localFile }) {
                try LocalFiles.remove(item)
            }
        }
        catch { message = error.localizedDescription; return }
        library.files.removeAll { $0.id == item.id }
        library.automaticCopies?.remove(item.id)
        if item.source == .local {
            library.favorites.removeAll { $0.id == item.id }
            library.recent.removeAll { $0.id == item.id }
            for i in library.lists.indices { library.lists[i].items.removeAll { $0.id == item.id } }
            let remaining = queue.filter { $0.id != item.id }
            if current?.id == item.id {
                stopWave()
                resolveTask?.cancel()
                lyricTask?.cancel()
                audio.stop()
                streamingQuality = ""
                loading = false
                showPlayer = false
                queue = []
                index = 0
            } else {
                let existing = current
                queue = remaining
                index = queue.firstIndex { $0.id == existing?.id } ?? 0
            }
        } else {
            var remote = item
            remote.localFile = nil
            remote.localCover = nil
            library.replace(remote)
            queue = queue.map { $0.id == item.id ? remote : $0 }
        }
        queueBackup = nil
        shuffled = false
        snapshot()
    }
}
