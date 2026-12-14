import Foundation
import XCTest
@testable import RXPlaya

final class SearchTests: XCTestCase {
    func testIndependentPagesAndDuplicateCursors() {
        let local = Track(source: .local, key: "a", title: "Test", artist: "Group")
        let remote = Track(source: .vk, key: "a", title: "Test", artist: "Group")
        var page = SearchPage(items: [local])
        page.merge(SearchBatch(items: [remote], next: "50"), source: .vk, category: .track)
        page.merge(SearchBatch(next: "50"), source: .soundcloud, category: .track)
        page.merge(SearchBatch(error: "Временная ошибка"), source: .soundcloud, category: .track)
        XCTAssertEqual(page.cursors[SearchLane(source: .soundcloud, category: .track)], "50")
        page.merge(SearchBatch(items: [remote], next: "50"), source: .vk, category: .track)
        page.deduplicate()
        XCTAssertEqual(page.items, [local, remote])
        XCTAssertNil(page.cursors[SearchLane(source: .vk, category: .track)])
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.messages.count, 2)
        page.merge(SearchBatch(), source: .soundcloud, category: .track)
        XCTAssertFalse(page.hasMore)
    }

    func testFiltersReuseOneVKPageAndKeepAlbumCursorSeparate() {
        let vk = SearchLane.lanes(for: .vk)
        XCTAssertEqual(vk.count, 1)
        XCTAssertTrue(vk[0].supports(.artist))
        XCTAssertTrue(vk[0].supports(.album))
        XCTAssertEqual(SearchLane.lanes(for: .yandex).count, 3)
        var page = SearchPage()
        page.merge(SearchBatch(next: "10"), source: .spotify, category: .artist)
        page.merge(SearchBatch(next: "10"), source: .spotify, category: .album)
        page.merge(SearchBatch(), source: .spotify, category: .artist)
        XCTAssertFalse(page.hasMore(for: .artist))
        XCTAssertTrue(page.hasMore(for: .album))
        XCTAssertTrue(page.messages.isEmpty)
    }

    func testLocalSearchDoesNotRequestAPage() async {
        let local = Track(source: .local, key: "a", title: "Весна", artist: "Группа")
        let page = await Catalog().search("гру ВЕСНА", source: .local, local: [local, local])
        XCTAssertEqual(page.items, [local])
        XCTAssertTrue(page.messages.isEmpty)
        XCTAssertFalse(page.hasMore)
    }

    func testEntityIdentityUsesTheOriginalPermalink() throws {
        let one = SearchEntity(source: .spotify, name: "One", subtitle: "",
                               link: try XCTUnwrap(URL(string: "https://open.spotify.com/artist/1")))
        let two = SearchEntity(source: .yandex, name: "One", subtitle: "",
                               link: try XCTUnwrap(URL(string: "https://music.yandex.ru/artist/1")))
        var page = SearchPage()
        page.merge(SearchBatch(entities: [one, one]), source: .spotify, category: .artist)
        page.merge(SearchBatch(entities: [two]), source: .yandex, category: .artist)
        page.deduplicate()
        XCTAssertEqual(page.artists, [one, two])
        XCTAssertTrue(page.albums.isEmpty)
    }

    func testPlaylistLinkCannotRedirectTheAPI() throws {
        let link = "https://open.spotify.com/intl-ru/playlist/Abc1?si=test"
        XCTAssertEqual(try AccountIntegration.spotifyPlaylistID(link), "Abc1")
        for value in ["https://open.spotify.com.invalid/playlist/abc", "https://open.spotify.com/track/id",
                      "https://open.spotify.com/playlist/abc/extra", "http://open.spotify.com/playlist/id"] {
            XCTAssertThrowsError(try AccountIntegration.spotifyPlaylistID(value))
        }
    }

    func testSpotifyMetadataPreservesTimingAndCredits() throws {
        var row: [String: Any] = [
            "id": "test1", "name": "Song", "type": "track", "duration_ms": 125_250,
            "artists": [["name": "Group"], ["name": "Artist"]],
            "album": ["name": "Album", "images": [["url": "https://i.scdn.co/image/test"]]] as [String: Any],
            "external_ids": ["isrc": "ABC"], "external_urls": ["spotify": "https://example.com/untrusted"]
        ]
        for key in ["track", "item"] {
            let item = try XCTUnwrap(AccountIntegration.spotifyTrack([key: row]))
            XCTAssertEqual(item.artist, "Group, Artist")
            XCTAssertEqual(item.duration, 125.25)
            XCTAssertEqual(item.album, "Album")
            XCTAssertEqual(item.isrc, "ABC")
            XCTAssertEqual(item.permalink?.absoluteString, "https://open.spotify.com/track/test1")
            XCTAssertEqual(item.artwork?.host, "i.scdn.co")
        }
        row["type"] = "episode"
        XCTAssertNil(AccountIntegration.spotifyTrack(row))
        row["type"] = "track"
        row["is_local"] = true
        XCTAssertNil(AccountIntegration.spotifyTrack(row))
        XCTAssertNil(AccountIntegration.spotifyTrack(["track": NSNull()]))
    }

    func testSpotifyOffsetsOnlyAdvanceOnOriginalEndpoint() throws {
        let url = try AccountIntegration.requestURL(.spotify, collection: .playlist("abc"), cursor: nil)
        let base = "https://api.spotify.com/v1/playlists/abc/items?offset="
        XCTAssertEqual(try AccountIntegration.spotifyOffset(["next": base + "50050"], url: url, previous: 50000), "50050")
        for value in [base + "42", base + "-1", base + "oops", "https://wrong.example/items?offset=50"] {
            XCTAssertThrowsError(try AccountIntegration.spotifyOffset(["next": value], url: url, previous: 42))
        }
        XCTAssertNil(try AccountIntegration.spotifyOffset(["next": NSNull()], url: url, previous: 0))
    }

    func testVideoDurationsAndLink() throws {
        XCTAssertEqual(AccountIntegration.videoSeconds("PT3M14S"), 194)
        XCTAssertEqual(AccountIntegration.videoSeconds("P1DT2H3M1.5S"), 93_781.5)
        XCTAssertEqual(AccountIntegration.videoSeconds("00:42"), 0)
        let snippet = ["title": "Up &amp; Down", "channelTitle": "Artist - Topic"]
        let row: [String: Any] = ["id": ["videoId": "id_123-"], "snippet": snippet]
        let video = try XCTUnwrap(AccountIntegration.youtubeTrack(row, seconds: 194))
        XCTAssertEqual(video.title, "Up & Down")
        XCTAssertEqual(video.artist, "Artist")
        XCTAssertEqual(video.permalink?.absoluteString, "https://www.youtube.com/watch?v=id_123-")
        XCTAssertNil(AccountIntegration.youtubeTrack(["id": ["videoId": "id&next=1"], "snippet": snippet], seconds: 0))
    }

    func testSoundCloudPrefersHighestGrantedAudio() {
        let media = ["hls_aac_256_url", "hls_aac_160_url", "hls_mp3_128_url", "hls_aac_96_url"]
        let urls = media.reduce(into: [String: Any]()) { $0[$1] = "https://cdn.sndcdn.com/" + $1 }
        XCTAssertEqual(SoundCloud.streams(urls).map(\.url.lastPathComponent), media)
        let track = SoundCloud.track(["id": 42, "title": "Song", "bpm": 120, "instrumental": true])
        XCTAssertEqual(track?.bpm, 120)
        XCTAssertEqual(track?.instrumental, true)
    }
}
