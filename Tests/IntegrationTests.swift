import Foundation
import XCTest
@testable import RXPlaya

final class IntegrationTests: XCTestCase {
    private let spotifyID = "0123456789abcdef0123456789abcdef"
    private let googleID = "1234-abc.apps.googleusercontent.com"

    func testPKCEAndExactRedirects() throws {
        for service in LinkedService.allCases {
            let clientID = service == .spotify ? spotifyID : googleID
            let login = try NativeLogin(service, clientID: clientID)
            let next = try NativeLogin(service, clientID: clientID)
            XCTAssertNotEqual(login.state, next.state)
            XCTAssertNotEqual(login.verifier, next.verifier)
            let items = try XCTUnwrap(URLComponents(url: login.url, resolvingAgainstBaseURL: false)?.queryItems)
            func value(_ key: String) -> String? { items.first { $0.name == key }?.value }
            XCTAssertEqual(value("client_id"), clientID)
            XCTAssertEqual(value("response_type"), "code")
            XCTAssertEqual(value("state"), login.state)
            XCTAssertEqual(value("code_challenge_method"), "S256")
            XCTAssertEqual(value("code_challenge"), SoundCloud.pkceChallenge(login.verifier))
            XCTAssertNil(value("client_secret"))
            XCTAssertNil(value("code_verifier"))
            XCTAssertEqual(value("redirect_uri"), service == .spotify
                           ? "rxplaya-spotify://callback" : "com.googleusercontent.apps.1234-abc:/oauth2redirect")
            let callback = try XCTUnwrap(URL(string: login.redirect + "?state=\(login.state)&code=a%2Bb"))
            XCTAssertEqual(try login.authorizationCode(from: callback), "a+b")
            XCTAssertThrowsError(try next.authorizationCode(from: callback))
        }
    }

    func testRejectsAmbiguousAndUnrelatedOAuthResponses() throws {
        let login = try NativeLogin(.spotify, clientID: spotifyID)
        let state = login.state
        let examples = [
            "rxplaya-spotify://callback.invalid?state=\(state)&code=c",
            "rxplaya-spotify://callback/?state=\(state)&code=c",
            "rxplaya-spotify://callback?state=\(state)&state=\(state)&code=c",
            "rxplaya-spotify://callback?state=\(state)&code=c&code=d",
            "rxplaya-spotify://callback?state=\(state)&code=c#fragment",
            "rxplaya-spotify://callback?state=\(state)&error=access_denied",
            "rxplaya-spotify://callback?code=c"
        ]
        for value in examples {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertThrowsError(try login.authorizationCode(from: url))
        }
        XCTAssertThrowsError(try NativeLogin(.google, clientID: "abc://attacker.apps.googleusercontent.com"))
        XCTAssertThrowsError(try NativeLogin(.spotify, clientID: ""))
    }

    func testProfilesRejectUntrustedImageLocations() throws {
        let profile = try AccountIntegration.parseProfile(
            ["sub": "u1", "name": "Имя", "picture": "https://i.googleusercontent.com.invalid/file"], service: .google)
        XCTAssertEqual(profile.displayName, "Имя")
        XCTAssertNil(profile.picture)
        let spotify = try AccountIntegration.parseProfile(
            ["id": "p1", "account_id": "permanent", "display_name": "User", "images": [["url": "https://i.scdn.co/image/photo"]]],
            service: .spotify)
        XCTAssertEqual(spotify.id, "permanent")
        XCTAssertEqual(spotify.picture?.host, "i.scdn.co")
        XCTAssertThrowsError(try AccountIntegration.parseProfile(["name": "No ID"], service: .google))
    }

    func testPlaylistRowsLinkOnlyToTheService() throws {
        let track: [String: Any] = ["id": "abc123", "name": "Track", "artists": [["name": "Artist"]],
                                    "external_urls": ["spotify": "https://example.org"]]
        for field in ["item", "track"] {
            let item = AccountIntegration.parseEntry([field: track], service: .spotify, collection: .playlist("p"))
            XCTAssertEqual(item?.link.absoluteString, "https://open.spotify.com/track/abc123")
            XCTAssertEqual(item?.subtitle, "Artist")
        }
        let snippet: [String: Any] = ["title": "Title", "resourceId": ["videoId": "id-_123"]]
        let video = AccountIntegration.parseEntry(["snippet": snippet, "id": "entryID"],
                                                 service: .google, collection: .playlist("list"))
        XCTAssertEqual(video?.link.absoluteString, "https://www.youtube.com/watch?v=id-_123")
        XCTAssertThrowsError(try AccountIntegration.requestURL(.spotify, collection: .playlist("bad/id"), cursor: nil))
        XCTAssertThrowsError(try AccountIntegration.requestURL(.spotify, collection: .likes, cursor: "https://example.org"))
        let url = try AccountIntegration.requestURL(.google, collection: .playlist("list"), cursor: "cursor&more=yes")
        let fields = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(fields.first { $0.name == "pageToken" }?.value, "cursor&more=yes")
        XCTAssertFalse(fields.contains { $0.name == "more" })
        XCTAssertEqual(url.host, "www.googleapis.com")
    }
}
