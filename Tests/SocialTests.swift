import Foundation
import XCTest
@testable import RXPlaya

final class SocialTests: XCTestCase {
    func testVKTrackKeepsOwnerAndDurationButDropsSignedURL() throws {
        let row: [String: Any] = [
            "owner_id": -12, "id": 13, "artist": "Radio", "title": "Late", "duration": 215,
            "url": "https://a.vkuseraudio.net/transient.mp3",
            "album": ["title": "Blue", "thumb": [
                "photo_300": "https://i.userapi.com/s.jpg",
                "photo_600": "https://i.userapi.com/l.jpg"
            ]] as [String: Any]
        ]
        let item = try XCTUnwrap(VK.track(row))
        XCTAssertEqual(item.key, "-12_13")
        XCTAssertEqual(item.duration, 215)
        XCTAssertEqual(item.album, "Blue")
        XCTAssertEqual(item.artwork?.lastPathComponent, "l.jpg")
        let stored = String(decoding: try JSONEncoder().encode(item), as: UTF8.self)
        XCTAssertFalse(stored.contains("transient.mp3"))
        XCTAssertNil(VK.track(["id": 123, "title": "Song"]))
    }

    func testVKExportImportsMetadataWithStableIDs() throws {
        let text = "\u{FEFF} # плейлист\r\nRadio — Intro\r\nDJ - Set - Live"
        let first = try VK.parseExport(text)
        XCTAssertEqual(first.map(\.title), ["Intro", "Set - Live"])
        XCTAssertEqual(first.map(\.id), try VK.parseExport(text).map(\.id))
        let json = #"{"response":{"items":[{"artist":"Radio","title":"Intro","duration_ms":90010,"album":{"title":"First"}}]}}"#
        let row = try XCTUnwrap(VK.parseExport(json).first)
        XCTAssertEqual(row.duration, 90.01, accuracy: 0.001)
        XCTAssertEqual(row.album, "First")
        XCTAssertNotEqual(first[0].id, row.id)
    }

    func testVKQuotedCSVReorderedHeadersAndMalformedRows() throws {
        let csv = "Название;Исполнитель\r\n\"Трек; номер \"\"1\"\"\";Имя\r\n"
        let item = try XCTUnwrap(VK.parseExport(csv).first)
        XCTAssertEqual(item.title, "Трек; номер \"1\"")
        XCTAssertEqual(item.artist, "Имя")
        XCTAssertThrowsError(try VK.parseExport("artist,title\n\"abc,abc"))
        XCTAssertThrowsError(try VK.parseExport("[]"))
        XCTAssertThrowsError(try VK.parseExport("A — B\nbroken"))
    }

    func testSoundCloudPKCEVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(SoundCloud.pkceChallenge(verifier), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testSoundCloudSearchAndWrappedLikesShareID() throws {
        let row: [String: Any] = ["id": 15, "title": "Night", "user": ["username": "Uploader"],
                                  "publisher_metadata": ["artist": "Composer", "isrc": "ABC"],
                                  "artwork_url": "https://i1.sndcdn.com/image-large.jpg",
                                  "duration": 12_345, "permalink_url": "https://soundcloud.com/user/song"]
        let result = try XCTUnwrap(SoundCloud.track(row))
        XCTAssertEqual(SoundCloud.track(["track": row]), result)
        XCTAssertEqual(result.key, "soundcloud:tracks:15")
        XCTAssertEqual(result.artist, "Composer")
        XCTAssertEqual(result.duration, 12.345, accuracy: 0.0001)
        XCTAssertEqual(result.artwork?.lastPathComponent, "image-t500x500.jpg")
        XCTAssertEqual(result.isrc, "ABC")
        XCTAssertNil(SoundCloud.track(["urn": "soundcloud:users:15", "title": "oops"]))
    }

    func testSoundCloudPageBoundariesAndQueryEncoding() throws {
        let current = try XCTUnwrap(URL(string: "https://api.soundcloud.com/me/likes/tracks"))
        let next = current.absoluteString + "?cursor=abc"
        XCTAssertEqual(try SoundCloud.nextPage(next, after: current).absoluteString, next)
        for link in ["https://api.soundcloud.com.example.org/me/likes/tracks",
                     "http://api.soundcloud.com/me/likes/tracks",
                     "https://user@api.soundcloud.com/me/likes/tracks",
                     "https://api.soundcloud.com:8443/me/likes/tracks",
                     "https://api.soundcloud.com/disconnect"] {
            XCTAssertThrowsError(try SoundCloud.nextPage(link, after: current))
        }
        let query = try SocialHTTP.makeURL("https://api.soundcloud.com/tracks", ["q": "A+B & C"])
        XCTAssertTrue(query.absoluteString.contains("A%2BB%20%26%20C"))
    }

    func testSoundCloudFormatPriorityFiltersUntrustedOrigins() {
        let candidates = SoundCloud.streams([
            "hls_mp3_128_url": "https://cdn.sndcdn.com/play.m3u8",
            "hls_aac_160_url": "https://cf.soundcloud.cloud/play.m3u8",
            "preview_mp3_128_url": "https://sndcdn.com.example.com/leak"
        ])
        XCTAssertEqual(candidates.map(\.url.host), ["cf.soundcloud.cloud", "cdn.sndcdn.com"])
        XCTAssertTrue(candidates.allSatisfy { $0.headers.isEmpty })
    }
}
