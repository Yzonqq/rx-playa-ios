import XCTest
@testable import RXPlaya

final class PlaybackLogicTests: XCTestCase {
    let source = Track(source: .spotify, key: "spotify", title: "Звёзды", artist: "Север",
                       duration: 183, isrc: "RXTEST1")
    func candidate(_ seconds: Double, _ title: String = "Звезды", _ artist: String = "Север") -> Track {
        Track(source: .yandex, key: "\(seconds)\(title)\(artist)", title: title, artist: artist, duration: seconds)
    }

    func testMatchDurationBothBoundariesAndWrongVersions() {
        let options = [candidate(180), candidate(186), candidate(179.99), candidate(186.001),
                       candidate(183, "Звёзды (Live)"), candidate(183, "Звёзды", "Юг"), candidate(0)]
        XCTAssertEqual(RecordingMatch.ranked(source, among: options).map(\.duration), [180, 186])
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
