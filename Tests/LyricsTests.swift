import Foundation
import XCTest
@testable import RXPlaya

private actor LyricProbe {
    var count = 0
    var active = 0
    var maximum = 0
    var cancelled = 0

    func load(_ request: URLRequest) async throws -> Data {
        count += 1
        active += 1
        maximum = max(maximum, active)
        defer { active -= 1 }
        let query = URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        if query.contains(where: { $0.value == "Old" }) {
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                cancelled += 1
                throw error
            }
        }
        try await Task.sleep(nanoseconds: 8_000_000)
        if request.url?.host == "lrclib.net" {
            return Data(#"{"syncedLyrics":"[00:02.03]First"}"#.utf8)
        }
        return Data("{}".utf8)
    }
}

final class LyricsTests: XCTestCase {
    private func song(_ name: String) -> Track {
        Track(source: .local, key: name, title: name, artist: "Artist", duration: 185)
    }

    func testLRCOffsetsRepeatedTagsAndWordTiming() {
        let lyrics = "[ar:artist]\n[00:02.5][00:13.003]<R><00:02.50>Two <00:02.70>words\n[offset:-100]"
        let rows = LyricParser.parse(lyrics)
        XCTAssertEqual(rows.map(\.text), ["Two words", "Two words"])
        XCTAssertEqual(rows.first?.time ?? -1, 2.4, accuracy: 0.0001)
        XCTAssertEqual(rows.last?.time ?? -1, 12.903, accuracy: 0.0001)
        XCTAssertEqual(LyricParser.parse("[1234,1000]a(1234,50)b(1284,950)"),
                       [LyricLine(time: 1.234, text: "ab")])
    }

    func testTrailingOffsetClampsAndOrdersAllTimestampFormats() {
        let lyrics = """
        [ar:Автор]
        [01:02][00:00:25]🎶 Раз &amp; два
        [2100,100]ритм
        [00:01.750]пульс
        [offset: -500]
        """
        XCTAssertEqual(LyricParser.parse(lyrics), [
            LyricLine(time: 0, text: "🎶 Раз & два"),
            LyricLine(time: 1.25, text: "пульс"),
            LyricLine(time: 1.6, text: "ритм"),
            LyricLine(time: 61.5, text: "🎶 Раз & два")
        ])
    }

    func testLRCLIBPicksClosestTimedVersionBeforePlainText() throws {
        let fixture = """
        [{"duration":180,"plainLyrics":"plain"},
         {"duration":238,"syncedLyrics":"[00:01.00]extended"},
         {"duration":181,"syncedLyrics":"[00:00.01]single"}]
        """
        let best = LyricParser.lrclib(Data(fixture.utf8), seconds: 180)
        XCTAssertEqual(best, [LyricLine(time: 0.01, text: "single")])
    }

    func testTTMLPreservesPronunciationAndNestedTiming() {
        let xml = """
        <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
        <p><span begin="2350ms">од</span><span begin="2.7s">но</span> &amp; два</p>
        <p begin="00:01:04.502">вместе</p>
        </div></body></tt>
        """
        let rows = LyricParser.document(Data(xml.utf8))
        XCTAssertEqual(rows.map(\.text), ["одно & два", "вместе"])
        XCTAssertEqual(rows.first?.time, 2.35)
        XCTAssertEqual(rows.last?.time, 64.502)
        XCTAssertTrue(LyricParser.parse("<html><p>error</p></html>").isEmpty)
    }

    func testPlusSyllablesAndUnisonPlainText() {
        let plus = #"{"lyrics":[{"time":1200,"syllabus":[{"time":1100,"text":"сло"},{"time":1240,"text":"во "},{"time":1375,"text":"два"}]}]}"#
        let unison = #"{"success":true,"data":{"syncType":"plain","lyrics":"раз\nдва"}}"#
        XCTAssertEqual(LyricParser.plus(Data(plus.utf8)), [LyricLine(time: 1.1, text: "слово два")])
        XCTAssertEqual(LyricParser.document(Data(unison.utf8)),
                       [LyricLine(time: nil, text: "раз"), LyricLine(time: nil, text: "два")])
    }

    func testFourRequestLimitAcrossMirrorsAndStores() async {
        let probe = LyricProbe()
        let stores = (0..<3).map { _ in LyricsStore { request in try await probe.load(request) } }
        let track = song("New")
        await withTaskGroup(of: Void.self) { group in
            for store in stores {
                group.addTask { _ = await store.lookup(track, only: .lyricsPlus) }
            }
        }
        let peak = await probe.maximum
        let count = await probe.count
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertGreaterThan(count, 4)
    }

    func testSwitchCancelsOldRequestsAndCachesOnlyCurrentAnswer() async throws {
        let probe = LyricProbe()
        let store = LyricsStore { request in try await probe.load(request) }
        let old = song("Old")
        let current = song("New")
        let pending = Task { await store.lookup(old, only: .lrclib) }
        for _ in 0..<100 {
            let active = await probe.active
            if active > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let result = await store.lookup(current, only: .lrclib)
        let previous = await pending.value
        let cached = await store.lookup(current, only: .lrclib)
        let requests = await probe.count
        let cancelled = await probe.cancelled
        XCTAssertNil(previous)
        XCTAssertEqual(result?.provider, .lrclib)
        XCTAssertEqual(result, cached)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(cancelled, 1)
    }
}
