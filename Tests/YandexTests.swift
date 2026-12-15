import Foundation
import XCTest
@testable import RXPlaya

final class YandexTests: XCTestCase {
    func testLoginKeepsStateInOneQueryItem() throws {
        let url = try Yandex.loginURL(state: "nonce&scope=extra")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "oauth.yandex.ru")
        XCTAssertEqual(items.first { $0.name == "state" }?.value, "nonce&scope=extra")
        XCTAssertFalse(items.contains { $0.name == "scope" })
        XCTAssertThrowsError(try Yandex.loginURL(state: ""))
    }

    func testOrderPreservesTiesAndPutsUnknownDatesLast() {
        let dates: [String?] = [
            nil, "2024-01-01T00:00:00Z", "1704067200000", "1704067201",
            "invalid", "2024-01-01T00:00:00.500Z", "1704067200"
        ]
        XCTAssertEqual(Yandex.likeOrder(dates), [3, 5, 1, 2, 6, 0, 4])
        XCTAssertTrue(Yandex.likeOrder([]).isEmpty)
    }

    func testLikesHydrateAllPagesAndReuseAnUnchangedRevision() async throws {
        let fixture = LikedLibrary()
        let api = Yandex(credential: { "fixture" }, transport: { try await fixture.respond($0) })
        let first = try await api.likes()
        let second = try await api.likes()
        XCTAssertEqual(first.map(\.key), (1...201).reversed().map { String($0) })
        XCTAssertEqual(first.first?.duration, 202.5)
        XCTAssertEqual(first.first?.artwork?.absoluteString, "https://avatars.yandex.net/c/1000x1000")
        XCTAssertEqual(second, first)
        let sizes = await fixture.batchSizes
        let revisions = await fixture.revisions
        XCTAssertEqual(sizes, [100, 100, 1])
        XCTAssertEqual(revisions, ["0", "7"])
    }

    func testMissingLibraryDoesNotEraseFavorites() async {
        let api = Yandex(credential: { "fixture" }, transport: { request in
            if request.url?.path == "/account/status" { return (Data(#"{"result":{"account":{"uid":42}}}"#.utf8), 200) }
            return (Data(#"{"result":{}}"#.utf8), 200)
        })
        do {
            _ = try await api.likes()
            XCTFail("Missing library must be reported as a failure")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testAnonymousSearchEscapesReservedCharactersAndOmitsAuthorization() async throws {
        let api = Yandex(credential: { nil }, transport: { request in
            XCTAssertEqual(request.url?.host, "api.music.yandex.net")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertTrue(request.url?.absoluteString.contains("%2B") == true)
            XCTAssertEqual(request.query("text"), "A+B & Я")
            return (Data(#"{"result":{"tracks":{"results":[{"id":7,"title":"Track","artists":[{"name":"Artist"}]}]}}}"#.utf8), 200)
        })
        let rows = try await api.search(" A+B & Я ")
        XCTAssertEqual(rows.map(\.key), ["7"])
    }

    func testPlaylistPreservesNestedTracksInServiceOrder() async throws {
        let api = Yandex(credential: { nil }, transport: { request in
            XCTAssertEqual(request.url?.host, "api.music.yandex.net")
            XCTAssertEqual(request.url?.path, "/users/listener/playlists/42")
            XCTAssertNil(request.url?.query)
            let payload = """
            {"result":{"title":"List","tracks":[
                {"track":{"id":21,"title":"One","artists":[{"name":"First"}]}},
                {"id":"11","title":"Two","ugcArtistName":"Second"}
            ]}}
            """
            return (Data(payload.utf8), 200)
        })
        let url = try XCTUnwrap(URL(string: "https://music.yandex.ru/users/listener/playlists/42?utm_source=share"))
        let (list, tracks) = try await api.playlist(url)
        XCTAssertEqual(list.id, "listener/42")
        XCTAssertEqual(tracks.map(\.key), ["21", "11"])
        XCTAssertEqual(tracks.map(\.artist), ["First", "Second"])
    }

    func testTicketNeverForwardsOAuthAndPrefersFullRecording() async throws {
        XCTAssertEqual(Yandex.defaultClient, "YandexMusicAndroid/24023621")
        let configured = Bundle.main.object(forInfoDictionaryKey: "YandexMusicClient") as? String
        let client = configured?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expected = client.isEmpty || client.hasPrefix("$(") ? Yandex.defaultClient : client
        let api = Yandex(credential: { "fixture" }, signingKey: { nil }, transport: { request in
            if request.url?.host == "api.music.yandex.net" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "OAuth fixture")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Yandex-Music-Client"), expected)
                XCTAssertEqual(request.url?.path, "/tracks/77/download-info")
                let rows = """
                {"result":[
                    {"codec":"mp3","bitrateInKbps":320,"preview":true,"url":"https://storage.yandex.net/sample"},
                    {"codec":"aac","bitrateInKbps":192,"downloadInfoUrl":"https://storage.yandex.net/info"}
                ]}
                """
                return (Data(rows.utf8), 200)
            }
            XCTAssertEqual(request.url?.absoluteString, "https://storage.yandex.net/info")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "X-Yandex-Music-Client"))
            XCTAssertFalse(request.httpShouldHandleCookies)
            let xml = "<info><host>storage.yandex.net</host><path>/file</path><ts>123</ts><s>fixture</s></info>"
            return (Data(xml.utf8), 200)
        })
        let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
        let stream = try await api.stream(track, lossless: true)
        XCTAssertEqual(stream.quality, "AAC · 192 кбит/с")
        XCTAssertTrue(stream.headers.isEmpty)
        XCTAssertEqual(stream.url.absoluteString, "https://storage.yandex.net/get-aac/08874fbe509b57c5997a13779e420230/123/file")
    }

    func testXMLAndJSONProduceTheSameSignedPath() {
        let documents = [
            """
            <?xml version="1.0"?>
            <download-info>
                <size>428</size><host id="base"> storage.yandex.net </host>
                <path><![CDATA[/folder/track%20one.mp3]]></path>
                <ts>1700000123</ts><s>salt</s>
            </download-info>
            """,
            #"{"host":"storage.yandex.net","path":"/folder/track%20one.mp3","ts":1700000123,"s":"salt"}"#,
            #"{"result":{"host":"storage.yandex.net","path":"/folder/track%20one.mp3","ts":"1700000123","s":"salt"}}"#
        ]
        for document in documents {
            // Fixed independently calculated digest catches a capital I substituted for lowercase l.
            let url = Yandex.audioURL(Data(document.utf8), codec: "mp3")
            XCTAssertEqual(url?.absoluteString, "https://storage.yandex.net/get-mp3/910439ac5775da0b1c98c6d0dd97c247/1700000123/folder/track%20one.mp3")
        }
        let xml = "<info><host>storage.yandex.net</host><path>/audio/abc&amp;xyz</path><ts>3</ts><s>salt</s></info>"
        let aac = Yandex.audioURL(Data(xml.utf8), codec: "he-aac-mp4")
        XCTAssertEqual(aac?.absoluteString, "https://storage.yandex.net/get-aac/02536d74ac53523c46f16e2c437ab70e/3/audio/abc&xyz")
    }

    func testRejectsIncompleteAmbiguousAndUntrustedTickets() {
        let documents = [
            "<info><host>storage.yandex.net</host><path>/file</path><ts>4</ts><size>42</size></info>",
            "<info><host>storage.yandex.net</host><path>/file</path><ts>4</ts><s>a</s><s>b</s></info>",
            "<info><host>storage.yandex.net</host><path>/file</path><ts>4</ts><s>x</s>",
            #"{"host":"a@storage.yandex.net","path":"/file","ts":4,"s":"salt"}"#,
            #"{"host":"storage.yandex.net:444","path":"/file","ts":4,"s":"salt"}"#,
            #"{"host":"storage.yandex.net","path":"/%2e%2e/file","ts":4,"s":"salt"}"#,
            #"{"host":"storage.yandex.net","path":"/file","ts":true,"s":"salt"}"#,
            #"{"host":"storage.yandex.net","path":"/file","ts":"4/a","s":"salt"}"#
        ]
        for document in documents {
            XCTAssertNil(Yandex.audioURL(Data(document.utf8), codec: "mp3"))
        }
    }

    func testBlankSigningKeySkipsSignedEndpointAndTriesLowerBitrate() async throws {
        let api = Yandex(credential: { "fixture" }, signingKey: { " \n " }, transport: { request in
            switch request.url?.path {
            case "/tracks/77/download-info":
                let json = """
                {"result":[
                    {"codec":"mp3","bitrateInKbps":320,"downloadInfoUrl":"https://storage.yandex.net/bad"},
                    {"codec":"aac","bitrateInKbps":256,"downloadInfoUrl":"https://storage.yandex.net/ok"},
                    {"codec":"mp3","bitrateInKbps":384,"downloadInfoUrl":"https://storage.yandex.net.example.org/leak"},
                    {"codec":"mp3","bitrateInKbps":128,"url":"https://storage.yandex.net/128"}
                ]}
                """
                return (Data(json.utf8), 200)
            case "/bad":
                return (Data("{}".utf8), 200)
            case "/ok":
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                let ticket = #"{"host":"storage.yandex.net","path":"/file","ts":123,"s":"fixture"}"#
                return (Data(ticket.utf8), 200)
            default:
                XCTFail("Unexpected request")
                throw URLError(.badURL)
            }
        })
        let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
        let stream = try await api.stream(track, lossless: true)
        XCTAssertEqual(stream.quality, "AAC · 256 кбит/с")
        XCTAssertEqual(stream.url.absoluteString, "https://storage.yandex.net/get-aac/08874fbe509b57c5997a13779e420230/123/file")
    }

    func testThrottledOrCancelledTicketDoesNotStartFallback() async {
        for status in [429, -1] {
            let api = Yandex(credential: { "fixture" }, signingKey: { nil }, transport: { request in
                if request.url?.path == "/tracks/77/download-info" {
                    let json = """
                    {"result":[
                        {"codec":"mp3","bitrateInKbps":320,"downloadInfoUrl":"https://storage.yandex.net/ticket"},
                        {"codec":"aac","bitrateInKbps":128,"url":"https://storage.yandex.net/128"}
                    ]}
                    """
                    return (Data(json.utf8), 200)
                }
                XCTAssertEqual(request.url?.path, "/ticket")
                if status < 0 { throw URLError(.cancelled) }
                return (Data(), status)
            })
            let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
            do {
                _ = try await api.stream(track, lossless: true)
                XCTFail("A cancelled or throttled ticket must terminate stream resolution")
            } catch {
                XCTAssertEqual(error is CancellationError, status < 0)
            }
            if status == 429 {
                do { _ = try await api.search("Трек"); XCTFail() } catch {}
            }
        }
    }

    func testResetInvalidatesAnInflightTicketEvenWithTheSameCredential() async {
        let fixture = AccountResetTicket()
        let api = Yandex(credential: { "fixture" }, signingKey: { nil }, transport: {
            try await fixture.respond($0)
        })
        await fixture.bind(api)
        let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
        do {
            _ = try await api.stream(track, lossless: false)
            XCTFail("An audio URL from an expired session was returned")
        } catch { XCTAssertTrue(error is CancellationError) }
        let requests = await fixture.count
        XCTAssertEqual(requests, 2)
    }

    func testDirectURLUsesOnlyTrustedAlternatives() async throws {
        let api = Yandex(credential: { "fixture" }, signingKey: { nil }, transport: { request in
            XCTAssertEqual(request.url?.path, "/tracks/77/download-info")
            let json = """
            {"result":[{"codec":"mp3","url":"https://storage.yandex.net.example.org/leak","urls":[
                "http://storage.yandex.net/insecure","https://guest@storage.yandex.net/user",
                "https://storage.yandex.net:444/port","https://storage.yandex.net/full"
            ]}]}
            """
            return (Data(json.utf8), 200)
        })
        let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
        let stream = try await api.stream(track, lossless: true)
        XCTAssertEqual(stream.url.absoluteString, "https://storage.yandex.net/full")
        XCTAssertTrue(stream.headers.isEmpty)
    }

    func testOnlyRawFLACIsLabelledLossless() async throws {
        let track = Track(source: .yandex, key: "77", title: "Трек", artist: "Артист")
        for mode in ["raw", "encraw"] {
            let api = Yandex(credential: { "fixture" }, signingKey: { "test-only" }, transport: { request in
                if request.url?.path == "/get-file-info" {
                    XCTAssertEqual(request.query("quality"), "lossless")
                    XCTAssertEqual(request.query("codecs"), "flac-mp4")
                    XCTAssertEqual(request.query("transports"), "raw")
                    XCTAssertFalse(request.query("sign")?.isEmpty ?? true)
                    let json = """
                    {"result":{"downloadInfo":{"transport":"\(mode)","codec":"flac-mp4","url":"https://storage.yandex.net/77"}}}
                    """
                    return (Data(json.utf8), 200)
                }
                let fallback = #"{"result":[{"codec":"mp3","url":"https://storage.yandex.net/fallback"}]}"#
                return (Data(fallback.utf8), 200)
            })
            let stream = try await api.stream(track, lossless: true)
            XCTAssertEqual(stream.quality, mode == "raw" ? "FLAC" : "MP3")
        }
    }

    func testRotorPaginatesAndContinuesNextTime() async throws {
        let api = Yandex(credential: { "fixture" }, preferences: { nil }, transport: { request in
            let last = request.query("queue").flatMap(Int.init) ?? 0
            let rows = (1...5).map { offset in
                #"{"track":{"id":\#(last + offset),"title":"Title","artists":[{"name":"Artist"}]}}"#
            }
            let json = #"{"result":{"sequence":[\#(rows.joined(separator: ","))]}}"#
            return (Data(json.utf8), 200)
        })
        let first = try await api.wave(nil)
        let second = try await api.wave(nil)
        XCTAssertEqual(first.map(\.key), (1...10).map { String($0) })
        XCTAssertEqual(second.map(\.key), (11...20).map { String($0) })
    }

    func testInvalidHostRejectedInPlaylistAndTicket() async {
        let api = Yandex(transport: { _ in
            XCTFail("Untrusted playlist must not reach network")
            throw URLError(.badURL)
        })
        do {
            let link = try XCTUnwrap(URL(string: "https://music.yandex.ru.example.org/playlist/id"))
            _ = try await api.playlist(link)
            XCTFail("Untrusted playlist accepted")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
        let xml = "<info><host>yandex.net.example.org</host><path>/file</path><ts>123</ts><s>f</s></info>"
        XCTAssertNil(Yandex.audioURL(Data(xml.utf8), codec: "mp3"))
    }
}

private extension URLRequest {
    func query(_ name: String) -> String? {
        guard let url else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == name })?.value
    }
}

private actor AccountResetTicket {
    private weak var client: Yandex?
    private(set) var count = 0

    func bind(_ api: Yandex) { client = api }

    func respond(_ request: URLRequest) async throws -> (Data, Int) {
        count += 1
        if request.url?.path == "/tracks/77/download-info" {
            let json = #"{"result":[{"codec":"mp3","downloadInfoUrl":"https://storage.yandex.net/ticket"}]}"#
            return (Data(json.utf8), 200)
        }
        XCTAssertEqual(request.url?.path, "/ticket")
        await client?.reset()
        let ticket = #"{"host":"storage.yandex.net","path":"/file","ts":123,"s":"fixture"}"#
        return (Data(ticket.utf8), 200)
    }
}

private actor LikedLibrary {
    private(set) var revisions: [String] = []
    private(set) var batchSizes: [Int] = []

    func respond(_ request: URLRequest) throws -> (Data, Int) {
        switch request.url?.path {
        case "/account/status":
            return (Data(#"{"result":{"account":{"uid":42}}}"#.utf8), 200)
        case "/users/42/likes/tracks":
            let revision = request.query("if-modified-since-revision") ?? ""
            revisions.append(revision)
            if revision == "7" { return (Data(), 202) }
            let rows = (1...201).map { id in
                #"{"id":\#(id),"albumId":"a","timestamp":\#(id)}"#
            }
            let json = #"{"result":{"library":{"revision":7,"tracks":[\#(rows.joined(separator: ","))]}}}"#
            return (Data(json.utf8), 200)
        case "/tracks":
            XCTAssertEqual(request.httpMethod, "POST")
            var parameters = URLComponents()
            parameters.percentEncodedQuery = String(data: request.httpBody ?? Data(), encoding: .utf8)
            let ids = try XCTUnwrap(parameters.queryItems?.first { $0.name == "track-ids" }?.value)
            let composite = ids.components(separatedBy: ",")
            batchSizes.append(composite.count)
            let rows = composite.reversed().map { value -> String in
                XCTAssertTrue(value.hasSuffix(":a"))
                let id = String(value.dropLast(2))
                return """
                {"id":"\(id)","title":"Track \(id)","artists":[{"name":"Artist"}],
                 "durationMs":202500,"coverUri":"avatars.yandex.net/c/%%"}
                """
            }
            let json = #"{"result":[\#(rows.joined(separator: ","))]}"#
            return (Data(json.utf8), 200)
        default:
            throw URLError(.badURL)
        }
    }
}
