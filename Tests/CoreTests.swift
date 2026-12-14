import Foundation
import XCTest
@testable import RXPlaya

final class CoreTests: XCTestCase {
    private func song(_ key: String, _ title: String, _ artist: String = "Eva", isrc: String? = nil) -> Track {
        Track(source: .local, key: key, title: title, artist: artist, duration: 183, isrc: isrc)
    }

    func testImportKeepsOrderAndRoundTrips() throws {
        var lib = Library()
        let older = song("a", "Первый")
        let newer = song("b", "Второй")
        lib.addLikes([older])
        lib.addLikes([newer, older])
        XCTAssertEqual(lib.favorites.map(\.key), ["b", "a"])
        lib.block(older)
        XCTAssertEqual(lib.favorites, [newer])
        lib.addLikes([older])
        XCTAssertTrue(lib.disliked.isEmpty)
        lib.record(older)
        lib.record(newer)
        lib.record(older)
        XCTAssertEqual(lib.plays["local:a"], 2)
        XCTAssertEqual(lib.recent, [older, newer])
        let copy = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(lib))
        XCTAssertEqual(copy.favorites, [older, newer])
        XCTAssertEqual(copy.recent, lib.recent)
    }

    func testWaveExcludesDislikedQueuedAndRecentAcrossCatalogs() {
        let blocked = song("1", "Sea — Road")
        let copy = Track(source: .vk, key: "9_1", title: "SEA ROAD", artist: "EVA")
        let record = song("2", "Second", isrc: "FRX123")
        let sameRecording = song("3", "Radio name", "Author", isrc: "frx123")
        let played = song("4", "Recent")
        let next = song("5", "New")
        let rows = WavePlan.candidates([copy, sameRecording, played, next, next],
                                       denied: [blocked], queued: [record], history: [played], memory: 75)
        XCTAssertEqual(rows, [next])
    }

    func testWaveAlternatesArtistsAndRespectsMemory() {
        let a = song("a", "One")
        let b = song("b", "Two")
        let c = song("c", "Three", "Alex")
        let d = song("d", "Four", "Alex")
        let rows = WavePlan.candidates([a, b, c, d], denied: [], queued: [], history: [d, a], memory: 1)
        XCTAssertEqual(rows, [a, c, b])
        XCTAssertEqual(WavePlan.candidates([a], denied: [], queued: [], history: [a], memory: 0), [a])
    }

    func testSmallLibraryOnlyRecyclesOldestPermittedRecording() {
        let songs = [song("a", "One"), song("b", "Two"), song("c", "Three"), song("d", "Four")]
        let allowed = WavePlan.refill(songs, denied: [songs[3]], queued: [songs[0]], history: songs, memory: 75)
        XCTAssertEqual(allowed, [songs[2]])
        let none = WavePlan.refill(songs, denied: songs, queued: [], history: songs, memory: 75)
        XCTAssertTrue(none.isEmpty)
    }

    func testRedirectChecksProviderStateAndUniqueness() throws {
        func check(_ input: String, source: Source = .yandex) throws -> String? {
            let url = try XCTUnwrap(URL(string: input))
            return try LoginRequest(source: source, url: url, state: "nonce").callback(url)
        }
        XCTAssertEqual(try check("https://music.yandex.ru/#state=nonce&access_token=t%2B1"), "t+1")
        XCTAssertEqual(try check("rxmusic://oauth/soundcloud?state=nonce&code=test", source: .soundcloud), "test")
        XCTAssertNil(try check("https://oauth.yandex.ru.example.org/#state=nonce&access_token=t"))
        XCTAssertNil(try check("https://oauth.vk.com/wrong#state=nonce&access_token=t", source: .vk))
        XCTAssertNil(try check("http://oauth.yandex.ru/#state=nonce&access_token=t"))
        XCTAssertThrowsError(try check("https://oauth.yandex.ru/#state=wrong&access_token=t"))
        XCTAssertThrowsError(try check("https://oauth.yandex.ru/?state=nonce#state=nonce&access_token=t"))
        XCTAssertThrowsError(try check("https://oauth.yandex.ru/#access_token=t"))
    }
}
