import XCTest
@testable import RXPlaya

final class PartyTests: XCTestCase {
    func testNormalizationMatchesGoCodes() {
        XCTAssertEqual(PartyProtocol.code(" aB-o il3 "), "AB0113")
        XCTAssertNil(PartyProtocol.code("ПРИВЕТ"))
        XCTAssertNil(PartyProtocol.code("ABCD"))
        XCTAssertNil(PartyProtocol.code("ABC123X"))
    }

    func testBearerTokenOnlyGoesInTheHeader() throws {
        XCTAssertNil(PartyProtocol.baseURL("http://server.example"))
        XCTAssertNil(PartyProtocol.baseURL("https://user:pass@server.example"))
        let origin = try XCTUnwrap(PartyProtocol.baseURL("https://server.example/demo"))
        let request = try PartyProtocol.socketRequest(origin: origin, code: "ABC123", token: "test-room")
        XCTAssertEqual(request.url?.absoluteString, "wss://server.example/demo/ws/parties/ABC123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-room")
        XCTAssertThrowsError(try PartyProtocol.socketRequest(origin: origin, code: "../", token: "test"))
    }

    func testEphemeralIdentityAndNoMediaAddresses() throws {
        let first = PartyProtocol.Invitation(displayName: "Слушатель")
        let second = PartyProtocol.Invitation(displayName: "Слушатель")
        XCTAssertNotEqual(first.userId, second.userId)
        XCTAssertNotEqual(first.deviceId, second.deviceId)
        let local = Track(source: .local, key: "77", title: "Трек", artist: "Группа", localFile: "test.wav")
        XCTAssertNil(PartyProtocol.Song(local))
        for (source, key) in [(Source.vk, "-22_33"), (.soundcloud, "soundcloud:tracks:99"), (.yandex, "123")] {
            let item = Track(source: source, key: key, title: "Song", artist: "Artist",
                             artwork: URL(string: "https://example.org/private.png"),
                             permalink: URL(string: "https://example.org/private.mp3"), localFile: "file.flac")
            let song = try XCTUnwrap(PartyProtocol.Song(item))
            XCTAssertEqual(song.localTrack?.id, item.id)
            let command = PartyProtocol.Command(action: "setTrack", track: song, positionMs: 42, isPlaying: true)
            let encoded = String(decoding: try JSONEncoder().encode(command), as: UTF8.self)
            XCTAssertFalse(encoded.contains("example.org"))
            XCTAssertFalse(encoded.contains("file.flac"))
        }
        let forged = Track(source: .yandex, key: "https://example.org", title: "Song", artist: "Artist")
        XCTAssertNil(PartyProtocol.Song(forged))
    }

    func testFastestSampleAndPlayLead() throws {
        var clock = PartyClock()
        clock.record(sent: 100, received: 300, server: 250)
        clock.record(sent: 400, received: 420, server: 440)
        clock.record(sent: 600, received: 740, server: 690)
        XCTAssertEqual(clock.offset, 30)
        let data = Data("""
        {"type":"state","playback":{"seq":1,"isPlaying":true,"anchorMs":1000,"positionMs":500,
        "track":{"videoId":"vk-audio:-2:6","title":"Song","artist":"Artist","durationMs":3500}}}
        """.utf8)
        let event = try JSONDecoder().decode(PartyProtocol.Frame.self, from: data)
        let playback = try XCTUnwrap(event.playback)
        XCTAssertEqual(playback.track?.localTrack?.key, "-2_6")
        XCTAssertEqual(playback.seconds(at: 900), 0.5)
        XCTAssertEqual(playback.seconds(at: 2_500), 2)
        XCTAssertEqual(playback.seconds(at: 8_000), 3.5)
    }

    func testPausedHeartbeatAndWelcome() throws {
        let data = Data("""
        {"type":"welcome","party":{"code":"ABC123","hostOnlyControl":true,"maxMembers":5,"serverMs":10,
        "members":[{"memberId":"sample","displayName":"Я","isHost":true,"connected":true}],
        "playback":{"seq":4,"isPlaying":false,"anchorMs":0,"positionMs":1200,"track":null}}}
        """.utf8)
        let frame = try JSONDecoder().decode(PartyProtocol.Frame.self, from: data)
        let snapshot = try XCTUnwrap(frame.party)
        XCTAssertEqual(snapshot.members.first?.displayName, "Я")
        XCTAssertTrue(snapshot.hostOnlyControl)
        XCTAssertEqual(snapshot.playback.seconds(at: 10_000), 1.2)
    }
}
