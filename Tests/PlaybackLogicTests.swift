import XCTest
@testable import RXPlaya

final class PlaybackLogicTests: XCTestCase {
    let source = Track(source: .spotify, key: "spotify", title: "Звёзды", artist: "Север",
                       duration: 183, isrc: "RXTEST1")
    func candidate(_ seconds: Double, _ title: String = "Звезды", _ artist: String = "Север") -> Track {
        Track(source: .yandex, key: "\(seconds)\(title)\(artist)", title: title, artist: artist, duration: seconds)
    }

    func testMatchDurationBothBoundariesAndWrongVersions() {
        let options = [candidate(168), candidate(198), candidate(167.999), candidate(198.001),
                       candidate(183, "Звёзды (Live)"), candidate(183, "Звёзды", "Юг"), candidate(0)]
        XCTAssertEqual(RecordingMatch.ranked(source, among: options).map(\.duration), [168, 198])
    }

    func testMatchPrefersKnownISRCAndRejectsConflictingOne() {
        var right = candidate(181)
        right.isrc = "rxtest1"
        var wrong = candidate(183)
        wrong.isrc = "RXTEST2"
        XCTAssertEqual(RecordingMatch.ranked(source, among: [wrong, candidate(182), right]), [right, candidate(182)])
    }

    func testVideoNamesRetainMixLabels() {
        let yes = Track(source: .youtube, key: "abc", title: "Север — Звёзды (Official Music Video)",
                        artist: "Label", duration: 184)
        let no = Track(source: .youtube, key: "def", title: "Север — Звёзды (Remix)",
                       artist: "Label", duration: 184)
        XCTAssertEqual(RecordingMatch.ranked(source, among: [no, yes]), [yes])
    }

    func testArtistCreditsAreDeduplicatedBeforeBuildingTheQuery() {
        let repeated = candidate(184, "Ночь feat. Гость", "  Эндшпиль, ЭНДШПИЛЬ ,Эндшпиль & Гость, Гость ")
        let simple = candidate(184, "Ночь", "Эндшпиль feat.Гость")
        let identity = RecordingMatch.Identity(repeated)
        XCTAssertEqual(identity.query, "Эндшпиль Ночь")
        XCTAssertEqual(identity.credit, RecordingMatch.Identity(simple).credit)
        XCTAssertEqual(RecordingMatch.Identity(candidate(180, "Rio", "Duran Duran")).query, "Duran Duran Rio")
        let wrongMain = candidate(183, "Ночь", "Гость & Эндшпиль")
        XCTAssertEqual(RecordingMatch.ranked(repeated, among: [wrongMain, simple]), [simple])
    }

    func testVariousCreditsMatchWithoutDiscardingTheVersion() {
        let versions = [
            candidate(180, "Звёзды ft.Гость", "Север,Север"),
            candidate(181, "Звезды (feat. Свет)", "Север & Гость"),
            candidate(182, "Звезды [featuring Свет и Гость]", "Север ft. Свет"),
            candidate(183, "Звёзды FEAT Гость & Друг", "Север&Друг"),
            candidate(184, "Звезды", "Север, Север, & feat. Гость")
        ]
        XCTAssertEqual(RecordingMatch.ranked(source, among: versions).count, versions.count)
        let different = [
            candidate(183, "Звёзды feat. Друг (Remix)"),
            candidate(183, "Звёзды feat. Гость - DJ Remix"),
            candidate(183, "Звёзды ft. Друг Live"),
            candidate(183, "Звёзды (feat. Друг) [Инструментал]"),
            candidate(183, "Звёзды (feat. Друг Remix)")
        ]
        XCTAssertTrue(RecordingMatch.ranked(source, among: different).isEmpty)
    }

    func testVideoUploaderAndTopicChannelFallback() {
        let youtube = Track(source: .youtube, key: "clip",
                            title: "Север feat. Свет — Звёзды (Official Music Video) [4K]",
                            artist: "Лейбл", duration: 198)
        let soundcloud = Track(source: .soundcloud, key: "audio", title: "Север &amp; Гость - Звезды ft. Свет",
                               artist: "Studio", duration: 168)
        let topic = Track(source: .youtube, key: "topic", title: "Звёзды [Official Audio]",
                          artist: "Север - Topic", duration: 183)
        let remix = Track(source: .youtube, key: "mix", title: "Север — Звёзды (DJ Remix) | Official Video",
                          artist: "Лейбл", duration: 183)
        XCTAssertEqual(RecordingMatch.Identity(youtube).query, "Север Звёзды")
        XCTAssertEqual(RecordingMatch.Identity(soundcloud).query, "Север Звезды")
        XCTAssertEqual(RecordingMatch.Identity(topic).query, "Север Звёзды")
        XCTAssertEqual(RecordingMatch.ranked(source, among: [youtube, soundcloud, topic, remix]),
                       [topic, youtube, soundcloud])
        let target = candidate(183, "Звёзды (DJ Remix)")
        let otherMix = candidate(183, "Звёзды (Night Remix)")
        XCTAssertEqual(RecordingMatch.ranked(target, among: [source, otherMix, remix]), [remix])
    }

    func testMetadataWithoutDurationStillRejectsWrongArtistsAndConflictingISRC() {
        let original = RecordingMatch.Identity(source)
        var same = candidate(0, "Звёзды", "Север feat. Гость")
        same.isrc = "rx-test-1"
        XCTAssertTrue(original.matchesMetadata(RecordingMatch.Identity(same)))
        XCTAssertTrue(RecordingMatch.ranked(source, among: [same]).isEmpty)
        same.isrc = "RXTEST2"
        XCTAssertFalse(original.matchesMetadata(RecordingMatch.Identity(same)))
        XCTAssertFalse(original.matchesMetadata(RecordingMatch.Identity(candidate(0, "Звёзды", "Юг"))))
    }

    func testInstrumentalDoesNotAssumeMissingLyricsMeanNoVocals() {
        let anonymous = candidate(179)
        var explicit = candidate(191, "Nocturne")
        explicit.instrumental = true
        let tagged = candidate(212, "Вальс (Instrumental)")
        let prefs = WavePreferences(language: .instrumental)
        let hybrid = HybridWave(prefs, library: Library(), chart: [])
        XCTAssertEqual(hybrid.rank([anonymous, explicit, tagged]), [explicit, tagged])
    }

    func testHybridFiltersLanguageNoveltyAndMood() {
        var fast = candidate(221, "Drive", "All")
        fast.bpm = 145
        let slow = candidate(214, "Quiet", "All")
        let known = candidate(215, "Lights", "All")
        let library = Library(favorites: [known])
        let prefs = WavePreferences(moodEnergy: .active, diversity: .discover, language: .notRussian)
        let hybrid = HybridWave(prefs, library: library, chart: [])
        XCTAssertEqual(hybrid.rank([slow, source, known, fast, fast]), [fast, slow])
    }

    func testRotorOrderingSurvivesFilteringAndLongSkipSequence() {
        let songs = (0..<140).map { candidate(Double(120 + $0), "Песня \($0)", $0 % 4 == 0 ? "A" : "B") }
        var history: [Track] = []
        for n in 0..<137 {
            let batch = WavePlan.refill(songs, denied: [songs[139]], queued: [], history: history,
                                        memory: 500, preserveOrder: true)
            XCTAssertEqual(batch.first, songs[n])
            history.insert(songs[n], at: 0)
        }
    }

    func testOldLibraryDoesNotRequireCacheOrAnalysisFields() throws {
        let raw = #"{"files":[],"favorites":[],"recent":[],"lists":[],"disliked":[],"offsets":{},"queries":[],"plays":{},"lastQueue":[],"lastIndex":0}"#
        let library = try JSONDecoder().decode(Library.self, from: Data(raw.utf8))
        XCTAssertNil(library.automaticCopies)
    }

    func testOnlyCompleteDirectAudioCanEnterAutomaticStorage() {
        let url = URL(string: "https://example.org/song.flac")!
        XCTAssertTrue(Stream(url: url, quality: "FLAC").cacheable)
        XCTAssertFalse(Stream(url: url, quality: "MP3 · фрагмент").cacheable)
        XCTAssertFalse(Stream(url: url, quality: "VK · HLS").cacheable)
        XCTAssertFalse(Stream(url: url, headers: ["Authorization": "example"]).cacheable)
        XCTAssertFalse(Stream(url: url.appendingPathExtension("m3u8")).cacheable)
    }
}
