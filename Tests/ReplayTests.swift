import XCTest
@testable import RXPlaya

final class ReplayTests: XCTestCase {
    private func song(_ key: String, _ artist: String = "Eva", _ album: String = "Echo") -> Track {
        Track(source: .local, key: key, title: "Track \(key)", artist: artist, album: album,
              duration: 10_000, localFile: "private-name.wav")
    }

    func testCountsStartsAndRanksEachLibraryIDOnce() {
        var library = Library()
        let older = song("a")
        let newer = song("b", "EVA")
        let missingAlbum = song("c", "Ada", "")
        library.files = [older, newer, missingAlbum, song("never")]
        library.favorites = [newer, older]
        [older, older, newer, missingAlbum, newer].forEach { library.record($0) }
        let report = ReplayStats(library)
        XCTAssertEqual(report.total, 5)
        XCTAssertEqual(report.distinct, 3)
        XCTAssertEqual(report.queue.map(\.key), ["b", "a", "c"])
        XCTAssertEqual(report.artists.map(\.count), [4, 1])
        XCTAssertEqual(report.albums.map(\.count), [4])
        XCTAssertEqual(report.albums.first?.tracks.map(\.key), ["b", "a"])
        XCTAssertFalse(report.shareText.contains("private-name"))
        XCTAssertFalse(report.shareText.contains("10000"))
    }

    func testAlbumsWithMatchingNamesDoNotMergeDifferentArtists() {
        var library = Library()
        library.record(song("1", "Duo"))
        library.record(song("2", "Solo"))
        library.record(song("1", "Duo"))
        let report = ReplayStats(library)
        XCTAssertEqual(report.albums.map(\.subtitle), ["Duo", "Solo"])
        XCTAssertEqual(report.albums.map(\.count), [2, 1])
    }

    func testMetadataRingDoesNotEraseOlderCounters() {
        var library = Library()
        let saved = song("saved")
        let recent = song("recent")
        library.lists = [Playlist(title: "Songs", items: [saved])]
        library.recent = [recent]
        library.plays = [saved.id: 12, recent.id: 1, "unknown": 10, "ignored": 0]
        let report = ReplayStats(library)
        XCTAssertEqual(report.total, 23)
        XCTAssertEqual(report.unavailable, 1)
        XCTAssertEqual(report.queue, [saved, recent])
        XCTAssertEqual(report.artists.first?.count, 13)
        XCTAssertFalse(report.shareText.contains("unknown"))
    }

    func testOnlyRecordedSongsProduceAChart() {
        var library = Library()
        library.favorites = [song("a")]
        let report = ReplayStats(library)
        XCTAssertTrue(report.songs.isEmpty)
        XCTAssertEqual(report.total, 0)
    }
}
