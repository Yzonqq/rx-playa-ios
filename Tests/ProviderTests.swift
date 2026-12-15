import Foundation
import XCTest
@testable import RXPlaya

/// No external request, account credentials or changes to the persistent cache.
private actor ProviderFixture {
    typealias Response = SoundCloudPublicClient.Response
    static let fresh = String(repeating: "A", count: 32)
    static let previous = String(repeating: "B", count: 32)

    enum Behavior: Sendable {
        case change(Int), unchanged, restricted, progressive, hls, badManifest, blocked
    }

    private let behavior: Behavior
    private var seen = [URLRequest]()
    init(_ behavior: Behavior) { self.behavior = behavior }
    func requests() -> [URLRequest] { seen }

    func fetch(_ request: URLRequest) async throws -> Response {
        seen.append(request)
        guard let url = request.url else { throw URLError(.badURL) }
        switch url.host {
        case "soundcloud.com":
            try await Task.sleep(nanoseconds: 5_000_000)
            let html = #"<script src="https://a-v2.sndcdn.com/assets/app-test.js"></script>"#
            return Response(status: 200, data: Data(html.utf8))
        case "a-v2.sndcdn.com":
            let js = "config={client_id:\"\(Self.fresh)\"}"
            return Response(status: 200, data: Data(js.utf8))
        case "api-v2.soundcloud.com":
            switch behavior {
            case .change(let code):
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                let current = query?.first { $0.name == "client_id" }?.value
                return Response(status: current == Self.fresh ? 200 : code, data: Data())
            case .unchanged: return Response(status: 401, data: Data())
            case .restricted: return Response(status: 403, data: Data("Access denied".utf8))
            default: return try media(url)
            }
        default: throw URLError(.badURL)
        }
    }

    private func media(_ url: URL) throws -> Response {
        func json(_ row: [String: Any]) throws -> Response {
            Response(status: 200, data: try JSONSerialization.data(withJSONObject: row))
        }
        let direct: [String: Any] = [
            "url": "https://api-v2.soundcloud.com/media/42/stream/progressive",
            "preset": "mp3_128_snippedOff", "format": ["protocol": "progressive", "mime_type": "audio/mpeg"]
        ]
        let segmented: [String: Any] = [
            "url": "https://api-v2.soundcloud.com/media/42/stream/hls",
            "preset": "aac_160k", "format": ["protocol": "hls", "mime_type": "audio/mp4; codecs=\"mp4a.40.2\""]
        ]
        if url.path == "/resolve" {
            var candidates = [direct, segmented]
            var policy = "ALLOW"
            if case .progressive = behavior { candidates = [direct] }
            if case .blocked = behavior { policy = "BLOCK" }
            return try json(["kind": "track", "id": 42, "streamable": true, "policy": policy,
                             "media": ["transcodings": candidates], "track_authorization": "public-playback"])
        }
        if url.path.hasSuffix("/hls") {
            if case .badManifest = behavior {
                return try json(["url": "https://media.sndcdn.com/index.html"])
            }
            return Response(status: 302, data: Data(), location: "https://media.soundcloud.cloud/list.m3u8?sig=a%2Bb")
        }
        if url.path.hasSuffix("/progressive") {
            return try json(["url": "https://media.sndcdn.com/track.mp3?sig=a%2Bb"])
        }
        throw URLError(.badURL)
    }
}

final class ProviderTests: XCTestCase {
    private func client(_ fixture: ProviderFixture) -> SoundCloudPublicClient {
        SoundCloudPublicClient { request in try await fixture.fetch(request) }
    }

    func testDiscoveryOnlyReadsSoundCloudAssetScriptsAndPublicIDs() {
        let html = """
        <script defer src="https://a-v2.sndcdn.com/assets/app-123.js"></script>
        <script src='//a-v2.sndcdn.com/assets/app-123.js'></script>
        <script src="https://a-v2.sndcdn.com.invalid/assets/app.js"></script>
        <script src="https://u@a-v2.sndcdn.com/assets/app.js"></script>
        <script src="https://a-v2.sndcdn.com/assets/../app.js"></script>
        <script src="http://a-v2.sndcdn.com/assets/app.js"></script>
        <script src="https://a-v2.sndcdn.com/assets/app.js?access_token=test"></script>
        <a href="https://a-v2.sndcdn.com/assets/other.js"></a>
        """
        XCTAssertEqual(SoundCloudPublicClient.assets(html).map(\.lastPathComponent), ["app-123.js"])
        let value = ProviderFixture.fresh
        XCTAssertEqual(SoundCloudPublicClient.publicID(in: "client_id:\"\(value)\""), value)
        XCTAssertNil(SoundCloudPublicClient.publicID(in: "client_secret:\"\(value)\""))
        XCTAssertNil(SoundCloudPublicClient.publicID(in: "client_id:\"\(value)x\""))
        XCTAssertNil(SoundCloudPublicClient.publicID(in: "access_token:\"\(value)\""))
    }

    func testConcurrentDiscoveryAndCacheShareOneFetch() async throws {
        let fixture = ProviderFixture(.progressive)
        let service = client(fixture)
        async let one = service.identifier(configured: nil)
        async let two = service.identifier(configured: nil)
        let values = try await [one, two]
        let again = try await service.identifier(configured: nil)
        XCTAssertEqual(values, [ProviderFixture.fresh, ProviderFixture.fresh])
        XCTAssertEqual(again, ProviderFixture.fresh)
        let requests = await fixture.requests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy {
            !$0.httpShouldHandleCookies && $0.value(forHTTPHeaderField: "Authorization") == nil &&
            $0.value(forHTTPHeaderField: "Cookie") == nil && $0.timeoutInterval <= 10
        })
    }

    func testOnePublicRefreshOnStaleCatalogID() async throws {
        let url = try SocialHTTP.makeURL("https://api-v2.soundcloud.com/search/tracks", ["q": "A+B"])
        for code in [401, 403] {
            let fixture = ProviderFixture(.change(code))
            let service = client(fixture)
            let result = try await service.response(for: url, configured: ProviderFixture.previous)
            XCTAssertEqual(result.status, 200)
            let again = try await service.identifier(configured: ProviderFixture.previous)
            XCTAssertEqual(again, ProviderFixture.fresh)
            let requests = await fixture.requests()
            XCTAssertEqual(requests.map { $0.url?.host }, [
                "api-v2.soundcloud.com", "soundcloud.com", "a-v2.sndcdn.com", "api-v2.soundcloud.com"
            ])
            XCTAssertTrue(requests.last?.url?.absoluteString.contains("q=A%2BB") == true)
        }
    }

    func testDenialAndUnchangedIDDoNotReplayRequests() async throws {
        let url = try SocialHTTP.makeURL("https://api-v2.soundcloud.com/search/tracks")
        for mode in [ProviderFixture.Behavior.unchanged, .restricted] {
            let fixture = ProviderFixture(mode)
            let service = client(fixture)
            do {
                let response = try await service.response(for: url, configured: ProviderFixture.fresh)
                XCTAssertEqual(response.status, 403)
            } catch SocialHTTP.Failure.status(let code) {
                XCTAssertEqual(code, 401)
            }
            let requests = await fixture.requests()
            XCTAssertEqual(requests.filter { $0.url?.host == "api-v2.soundcloud.com" }.count, 1)
            if case .restricted = mode { XCTAssertEqual(requests.count, 1) }
        }
    }

    func testMediaReturnsDirectOrSignedHLSURLWithoutCredentials() async throws {
        let link = try XCTUnwrap(URL(string: "https://soundcloud.com/artist/title"))
        for behavior in [ProviderFixture.Behavior.progressive, .hls, .badManifest] {
            let fixture = ProviderFixture(behavior)
            let cloud = SoundCloud(publicClient: client(fixture))
            let stream = try await cloud.publicStream(link, expected: "soundcloud:tracks:42")
            if case .hls = behavior {
                XCTAssertEqual(stream.url.pathExtension, "m3u8")
                XCTAssertTrue(stream.quality.contains("HLS"))
            } else {
                XCTAssertEqual(stream.url.pathExtension, "mp3")
            }
            XCTAssertEqual(stream.url.query, "sig=a%2Bb")
            XCTAssertTrue(stream.headers.isEmpty)
            let requests = await fixture.requests()
            XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        }
    }

    func testBlockedMediaNeverRequestsATranscoding() async throws {
        let fixture = ProviderFixture(.blocked)
        let cloud = SoundCloud(publicClient: client(fixture))
        let link = try XCTUnwrap(URL(string: "https://soundcloud.com/artist/title"))
        do {
            _ = try await cloud.publicStream(link, expected: "soundcloud:tracks:42")
            XCTFail("Blocked tracks must not yield stream URLs")
        } catch SocialHTTP.Failure.message { }
        let requests = await fixture.requests()
        XCTAssertFalse(requests.contains { $0.url?.path.hasPrefix("/media/") == true })
    }

    func testUnsafeMediaIsRejected() {
        XCTAssertNil(SoundCloud.mediaURL("https://media.sndcdn.com.invalid/list.m3u8", hls: true))
        XCTAssertNil(SoundCloud.mediaURL("https://api.soundcloud.com/tracks/1", hls: false))
        XCTAssertNil(SoundCloud.mediaURL("https://media.sndcdn.com/list.m3u8?oauth_token=value", hls: true))
        XCTAssertNil(SoundCloud.mediaURL("https://media.sndcdn.com/fake.html", hls: true))
        XCTAssertNil(SoundCloud.mediaURL("http://media.sndcdn.com/track.mp3", hls: false))
    }

    func testVKUsesSameCompatibleAgentAndPreservesSignedManifests() throws {
        let request = try VK.apiRequest("audio.getById", fields: ["audios": "-1_2"], token: "test-value")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        for host in ["vkuseraudio.net", "cs1.vkuseraudio.net", "userapi.com", "cdn.userapi.com"] {
            let url = "https://\(host)/pack/playlist.M3U8?sig=x%2By"
            let stream = try VK.playable(["url": url])
            XCTAssertEqual(stream.url.absoluteString, url)
            XCTAssertTrue(stream.quality.contains("HLS"))
            XCTAssertEqual(stream.headers.count, 1)
            XCTAssertEqual(stream.headers["User-Agent"], request.value(forHTTPHeaderField: "User-Agent"))
        }
        XCTAssertThrowsError(try VK.playable(["url": "https://userapi.com.invalid/a.m3u8"]))
        XCTAssertThrowsError(try VK.playable(["url": "https://userapi.com/a.m3u8?access_token=test"]))
        XCTAssertThrowsError(try VK.playable(["url": "https://vk.com/audio_api_unavailable.mp3"]))
    }
}
