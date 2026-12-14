import XCTest
@testable import RXPlaya

final class FrontendTests: XCTestCase {
    func testCompactDockSupportsTapsAndDragAtBothEdges() {
        let width: CGFloat = 375 - 2 * DockMetrics.gutter
        let slot = DockMetrics.slotWidth(width)
        XCTAssertEqual(MainTab.allCases, [.home, .search, .library, .wave, .settings])
        XCTAssertGreaterThanOrEqual(DockMetrics.slotHeight, 44)
        XCTAssertEqual(slot, 69.4, accuracy: 0.001)
        XCTAssertEqual(slot * 5 + DockMetrics.inset * 2, width, accuracy: 0.001)
        XCTAssertEqual(DockMetrics.selection(-20, width: width), .home)
        XCTAssertEqual(DockMetrics.selection(width + 20, width: width), .settings)
        for (i, tab) in MainTab.allCases.enumerated() {
            let x = DockMetrics.inset + slot * (CGFloat(i) + 0.5)
            XCTAssertEqual(DockMetrics.selection(x, width: width), tab)
        }
    }

    func testLongCreditPausesAtEachEndAndReturns() {
        let offsets = [0.0, 1.6, 2.6, 3.6, 5.2, 6.2, 7.2].map {
            ReadableLine.displacement($0, overflow: 56)
        }
        for (actual, expected) in zip(offsets, [0, 0, 28, 56, 56, 28, 0]) {
            XCTAssertEqual(actual, CGFloat(expected), accuracy: 0.001)
        }
        XCTAssertEqual(ReadableLine.displacement(3, overflow: 0), 0)
    }

    func testPersonalFeedExcludesBlockedAndLikedRecordingsAcrossCatalogues() {
        let star = Track(source: .yandex, key: "3", title: "Звезда", artist: "Север")
        let same = Track(source: .vk, key: "5", title: "ЗВЕЗДА", artist: "север")
        let blocked = Track(source: .local, key: "9", title: "Дождь", artist: "Север")
        let otherCopy = Track(source: .soundcloud, key: "8", title: "Дождь", artist: "Север")
        let fresh = Track(source: .yandex, key: "7", title: "Ветер", artist: "Север")
        let unrelated = Track(source: .yandex, key: "4", title: "Другой", artist: "Юг")
        let first = Playlist(title: "Сейчас", items: [star], pinned: true)
        var library = Library(favorites: [star], disliked: [blocked])
        library.record(star)
        library.lists = [Playlist(title: "Позже", items: []), first]
        let feed = HomeFeed.make(library: library, chart: [same, otherCopy, fresh, fresh, unrelated])
        XCTAssertEqual(feed.discoveries, [fresh])
        XCTAssertEqual(feed.replay, [star])
        XCTAssertEqual(feed.seed?.name, "Север")
        XCTAssertEqual(feed.circle.map(\.name), ["Север", "Юг"])
        XCTAssertEqual(feed.playlists.first, first)
    }

    func testRelatedArtistMatchesNameAndRemovesSelfAndDuplicates() async throws {
        let api = Yandex(credential: { nil }, transport: { request in
            switch request.url?.path {
            case "/search":
                XCTAssertTrue(request.url?.query?.contains("type=artist") == true)
                return (Data(#"{"result":{"artists":{"results":[{"id":7,"name":"Other"},{"id":"9","name":"RX"}]}}}"#.utf8), 200)
            case "/artists/9/brief-info":
                let data = """
                {"result":{"similarArtists":[{"id":9,"name":"RX"},{"id":12,"name":"Wave"},
                   {"id":14,"name":"WAVE"},{"id":19,"name":"Mix","various":true}],
                "popularTracks":[{"id":11,"title":"Sky","artists":[{"name":"RX"}],"durationMs":152000}]}}
                """
                return (Data(data.utf8), 200)
            default: throw URLError(.badURL)
            }
        })
        let radio = try await api.artistRadio(ArtistCard(name: "rx"))
        XCTAssertEqual(radio.artist.catalogID, "9")
        XCTAssertEqual(radio.similar.map(\.name), ["Wave"])
        XCTAssertEqual(radio.popular.first?.duration, 152)
    }

    func testLyricsReadIsSynchronousAndManualReloadReplacesTheDisplayedResult() async throws {
        let fixture = ChangingLyrics()
        let store = LyricsStore { _ in await fixture.next() }
        let song = Track(source: .local, key: "a", title: "Home", artist: "Radio", duration: 190)
        XCTAssertNil(store.cached(song, only: .lrclib))
        let first = await store.lookup(song, only: .lrclib)
        XCTAssertEqual(first?.lines.first?.text, "Line 1")
        XCTAssertEqual(store.cached(song, only: .lrclib), first)
        XCTAssertNil(store.cached(song, only: .lyricsPlus))
        let fromCache = await store.lookup(song, only: .lrclib)
        XCTAssertEqual(fromCache, first)
        let updated = await store.lookup(song, only: .lrclib, reload: true)
        XCTAssertEqual(updated?.lines.first?.text, "Line 2")
        XCTAssertEqual(store.cached(song, only: .lrclib), updated)
    }
}

private actor ChangingLyrics {
    private var revision = 0

    func next() -> Data {
        revision += 1
        return Data(#"{"syncedLyrics":"[00:02.03]Line \#(revision)"}"#.utf8)
    }
}
