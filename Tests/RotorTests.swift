import Foundation
import XCTest
@testable import RXPlaya

final class RotorTests: XCTestCase {
    private let seed = Track(source: .yandex, key: "77:8", title: "Трек", artist: "Артист")

    func testPreferencesPersistWithoutSendingAnUnsupportedLanguage() throws {
        let suite = "RotorTests." + UUID().uuidString
        let storage = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storage.removePersistentDomain(forName: suite) }
        XCTAssertNil(WavePreferences.stored(in: storage))
        let preferences = WavePreferences(moodEnergy: .calm, diversity: .discover, language: .instrumental, syncRatings: false)
        preferences.save(to: storage)
        XCTAssertEqual(WavePreferences.load(from: storage), preferences)
        XCTAssertEqual(preferences.stationSettings, [
            "type": "rotor", "moodEnergy": "calm", "diversity": "discover", "language": "any"
        ])
        XCTAssertEqual(WavePreferences.Language.notRussian.rawValue, "not-russian")
    }

    func testTrackStationSettingsCursorAndBatchSurviveRefill() async throws {
        let fixture = RotorFixture()
        let settings = WavePreferences(moodEnergy: .active, diversity: .favorite, language: .russian)
        let api = Yandex(credential: { "fixture" }, preferences: { settings }, transport: {
            try await fixture.respond($0)
        })
        try await api.applyWavePreferences(settings, seed: seed)
        let first = try await api.wave(seed)
        let song = try XCTUnwrap(first.first)
        XCTAssertEqual(song.bpm, 108)
        XCTAssertEqual(song.languageCode, "ru")
        XCTAssertNil(song.instrumental)
        let prefetch = await fixture.requests
        XCTAssertEqual(prefetch.map(\.url?.lastPathComponent), ["settings3", "tracks", "tracks"])
        XCTAssertTrue(prefetch.allSatisfy { $0.url?.path.hasPrefix("/rotor/station/track:77/") == true })
        XCTAssertEqual(try prefetch[0].body()["moodEnergy"] as? String, "active")
        XCTAssertEqual(try prefetch[0].body()["language"] as? String, "russian")
        XCTAssertEqual(prefetch[1].item("settings2"), "true")
        XCTAssertNil(prefetch[1].item("queue"))
        XCTAssertEqual(prefetch[2].item("queue"), "5")

        try await api.feedback(.started, track: song)
        try await api.feedback(.started, track: song)
        _ = try await api.wave(seed)
        try await api.feedback(.skipped, track: song, seconds: 4.25)
        try await api.feedback(.finished, track: song, seconds: 50)
        let nextSong = try XCTUnwrap(first.last)
        try await api.feedback(.started, track: nextSong)
        try await api.feedback(.finished, track: nextSong, seconds: 90)
        let allRequests = await fixture.requests
        XCTAssertEqual(allRequests.filter { $0.url?.lastPathComponent == "settings3" }.count, 1)
        let events = allRequests.filter { $0.url?.lastPathComponent == "feedback" }
        let types = try events.compactMap { try $0.body()["type"] as? String }
        XCTAssertEqual(types, ["radioStarted", "trackStarted", "skip", "trackStarted", "trackFinished"])
        XCTAssertEqual(events.compactMap { $0.item("batch-id") }, ["B0", "B0", "B0", "B5", "B5"])
        XCTAssertEqual(try events[2].body()["totalPlayedSeconds"] as? Double, 4.25)
        XCTAssertEqual(try events[4].body()["trackId"] as? String, "10")

        await api.resetWave()
        try await api.feedback(.started, track: song)
        _ = try await api.wave(nil)
        let afterReset = await fixture.requests
        XCTAssertEqual(afterReset.last?.url?.path, "/rotor/station/user:onyourwave/tracks")
        XCTAssertNil(afterReset[allRequests.count + 1].item("queue"))
    }

    func testRatingsUseUserCollectionsOutsideStationAndRespectOptOut() async throws {
        let fixture = RotorFixture()
        let api = Yandex(credential: { "fixture" }, preferences: { nil }, transport: { try await fixture.respond($0) })
        for event in [WaveFeedback.like, .unlike, .dislike, .undislike] {
            try await api.feedback(event, track: seed, inWave: false)
        }
        let all = await fixture.requests
        XCTAssertEqual(all.compactMap(\.url?.path), [
            "/account/status", "/users/42/likes/tracks/add-multiple", "/users/42/likes/tracks/remove",
            "/users/42/dislikes/tracks/add-multiple", "/users/42/dislikes/tracks/remove"
        ])
        for request in all.dropFirst() {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(String(data: request.httpBody ?? Data(), encoding: .utf8), "track-ids=77:8")
        }
        let optOut = Yandex(credential: { "fixture" }, preferences: { WavePreferences(syncRatings: false) }, transport: { _ in
            XCTFail("No account calls after opting out")
            throw URLError(.badURL)
        })
        try await optOut.feedback(.like, track: seed)
    }

    func testResetInvalidatesAnInflightStationBeforeNextRequest() async throws {
        let gate = RotorGate()
        let api = Yandex(credential: { "fixture" }, preferences: { nil }, transport: { _ in await gate.wait() })
        let task = Task { try await api.wave(nil) }
        await gate.waitForRequest()
        await api.resetWave()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Stale station populated the new queue")
        } catch is CancellationError {}
    }

    func testSearchUsesZeroBasedPageAndTotal() async throws {
        let api = Yandex(credential: { nil }, transport: { request in
            let page = try XCTUnwrap(request.item("page").flatMap(Int.init))
            let json = """
            {"result":{"tracks":{"perPage":1,"total":2,"results":[
                {"id":\(page),"title":"Track","instrumental":true,"artists":[{"name":"Artist"}]}
            ]}}}
            """
            return (Data(json.utf8), 200)
        })
        let page0 = try await api.searchPage("Трек")
        let page1 = try await api.searchPage("Трек", page: 1)
        XCTAssertTrue(page0.hasMore)
        XCTAssertFalse(page1.hasMore)
        XCTAssertEqual(page1.items.first?.key, "1")
        XCTAssertEqual(page1.items.first?.instrumental, true)
    }

    func testRawPreviewFallsBackToHighestCompletePermittedRendition() async throws {
        let api = Yandex(credential: { "fixture" }, signingKey: { "fixture" }, transport: { request in
            if request.url?.path == "/get-file-info" {
                let json = #"{"result":{"downloadInfo":{"transport":"raw","codec":"flac","preview":true,"url":"https://storage.yandex.net/preview"}}}"#
                return (Data(json.utf8), 200)
            }
            let json = """
            {"result":[
                {"codec":"mp3","bitrateInKbps":128,"url":"https://storage.yandex.net/128"},
                {"codec":"flac","transport":"encraw","url":"https://storage.yandex.net/encrypted"},
                {"codec":"mp3","bitrateInKbps":320,"url":"https://storage.yandex.net/320"}
            ]}
            """
            return (Data(json.utf8), 200)
        })
        let stream = try await api.stream(seed, lossless: true)
        XCTAssertEqual(stream.quality, "MP3 · 320 кбит/с")
        XCTAssertEqual(stream.url.path, "/320")
    }

    func testNoFallbackOrImmediateRetryWhenRateLimited() async {
        let api = Yandex(credential: { "fixture" }, signingKey: { "fixture" }, transport: { request in
            XCTAssertEqual(request.url?.path, "/get-file-info")
            return (Data(), 429)
        })
        do { _ = try await api.stream(seed, lossless: true); XCTFail() } catch {}
        do { _ = try await api.search("Трек"); XCTFail() } catch {}
    }
}

private extension URLRequest {
    func item(_ name: String) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    func body() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: httpBody ?? Data()) as? [String: Any])
    }
}

private actor RotorFixture {
    private(set) var requests = [URLRequest]()

    func respond(_ request: URLRequest) throws -> (Data, Int) {
        requests.append(request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "OAuth fixture")
        switch request.url?.lastPathComponent {
        case "status":
            return (Data(#"{"result":{"account":{"uid":42}}}"#.utf8), 200)
        case "tracks":
            let offset = request.item("queue").flatMap(Int.init) ?? 0
            let records = (1...5).map { n in
                #"{"track":{"id":\#(offset+n),"title":"Song","artists":[{"name":"Artist"}],"bpm":108,"language":"RU","lyricsInfo":{"hasAvailableSyncLyrics":false}}}"#
            }
            let json = #"{"result":{"batchId":"B\#(offset)","sequence":[\#(records.joined(separator: ","))]}}"#
            return (Data(json.utf8), 200)
        case "settings3", "feedback":
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            return (Data(#"{"result":"ok"}"#.utf8), 200)
        case "add-multiple", "remove":
            return (Data(#"{"result":{"revision":2}}"#.utf8), 200)
        default:
            throw URLError(.badURL)
        }
    }
}

private actor RotorGate {
    private var gate: CheckedContinuation<Void, Never>?

    func wait() async -> (Data, Int) {
        await withCheckedContinuation { gate = $0 }
        return (Data(#"{"result":{"sequence":[]}}"#.utf8), 200)
    }

    func waitForRequest() async {
        while gate == nil { await Task.yield() }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}
