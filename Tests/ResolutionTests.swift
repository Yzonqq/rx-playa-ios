import Foundation
import XCTest
@testable import RXPlaya

private actor LookupLog {
    private var order: [Source] = []
    func add(_ source: Source) { order.append(source) }
    func recorded() -> [Source] { order }
}

final class ResolutionTests: XCTestCase {
    private let original = Track(source: .spotify, key: "spotify", title: "Night", artist: "Group", duration: 182)

    func testFallbackNormalizesDuplicateCreditsAndFindsFourteenSecondDifference() async throws {
        let input = Track(source: .spotify, key: "original", title: "Ночь feat. Гость",
                          artist: "Эндшпиль, Эндшпиль & Гость", duration: 180)
        let log = LookupLog()
        var plan = PlaybackPlan(input, lossless: false, available: [.yandex, .soundcloud, .vk]) { source, query in
            await log.add(source)
            XCTAssertEqual(query, "Эндшпиль Ночь")
            if source == .yandex { return [] }
            return [
                Track(source: source, key: "remix", title: "Ночь (Remix)", artist: "Эндшпиль", duration: 180),
                Track(source: source, key: "match", title: "Эндшпиль — Ночь (feat. Гость)",
                      artist: "Лейбл", duration: 194)
            ]
        } resolve: { track, _ in
            XCTAssertEqual(track.key, "match")
            return Stream(url: URL(string: "https://media.sndcdn.com/song.mp3")!, quality: "MP3")
        }
        guard case .audio(let stream) = try await plan.next(video: false) else { return XCTFail() }
        XCTAssertEqual(stream.matched?.source, .soundcloud)
        XCTAssertEqual(stream.matched?.duration, 194)
        let order = await log.recorded()
        XCTAssertEqual(order, [.yandex, .soundcloud])
    }

    func testExhaustedFallbackKeepsYandexDiagnosticAndFifteenSecondLimit() async throws {
        let input = Track(source: .vk, key: "original", title: "Ночь (feat. Друг)",
                          artist: "Эндшпиль, Эндшпиль", duration: 180)
        let diagnostic = "Яндекс Музыка не предоставила доступ к записи."
        var plan = PlaybackPlan(input, lossless: true, available: [.yandex, .soundcloud]) { source, query in
            XCTAssertEqual(query, "Эндшпиль Ночь")
            return [Track(source: source, key: "candidate", title: "Ночь", artist: "Эндшпиль",
                          duration: source == .yandex ? 194 : 195.01)]
        } resolve: { track, _ in
            if track.source == .vk { throw RXError.message("ВК отклонил запрос.") }
            XCTAssertEqual(track.source, .yandex)
            throw RXError.message(diagnostic)
        }
        do {
            _ = try await plan.next(video: true)
            XCTFail()
        } catch RXError.message(let message) {
            XCTAssertTrue(message.contains("ВК отклонил запрос."))
            XCTAssertTrue(message.contains(diagnostic))
            XCTAssertTrue(message.contains("±15 с"))
        }
    }

    func testBlockedVideoCanFallThroughToSecondValidVideo() async throws {
        var plan = PlaybackPlan(original, lossless: false, available: [.youtube]) { source, query in
            XCTAssertEqual(query, "Group Night")
            return ["bad", "abcde123456", "fghij654321"].enumerated().map { index, key in
                Track(source: source, key: key, title: "Group — Night [Official Audio]",
                      artist: "Label", duration: 182 + Double(index))
            }
        } resolve: { _, _ in
            XCTFail("Video matches must go to the embedded player")
            throw URLError(.badURL)
        }
        guard case .video(let first) = try await plan.next(video: true),
              case .video(let second) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(first.key, "abcde123456")
        XCTAssertEqual(second.key, "fghij654321")
    }

    func testSkipPreviewAndContinueAfterRealPlayerRejections() async throws {
        let log = LookupLog()
        let input = original
        var plan = PlaybackPlan(input, lossless: true, available: [.yandex, .soundcloud, .youtube, .vk]) { source, _ in
            await log.add(source)
            let key = source == .youtube ? "AbCdEf_2345" : "1"
            return [Track(source: source, key: key, title: "Night", artist: "Group", duration: 180)]
        } resolve: { item, _ in
            Stream(url: URL(string: "https://cdn.example.org/\(item.key)")!,
                   quality: item.source == .yandex ? "MP3 · фрагмент" : "AAC")
        }
        guard case .audio(let first) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(first.matched?.source, .soundcloud)
        // The signed URL was returned, but AVPlayer later rejected it.
        guard case .video(let second) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(second.source, .youtube)
        guard case .audio(let third) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(third.matched?.source, .vk)
        do { _ = try await plan.next(video: true); XCTFail() } catch is RXError {}
        let order = await log.recorded()
        XCTAssertEqual(order, [.yandex, .soundcloud, .youtube, .vk])
    }

    func testDirectFailureOfflineAndWrongVersionCannotBlockVK() async throws {
        let log = LookupLog()
        let item = Track(source: .soundcloud, key: "a", title: "Group - Night", artist: "Uploader", duration: 180)
        var plan = PlaybackPlan(item, lossless: false, available: [.yandex, .soundcloud, .youtube, .vk]) { source, query in
            await log.add(source)
            XCTAssertEqual(query, "Group Night")
            if source == .yandex { throw URLError(.timedOut) }
            return [Track(source: source, key: "wrong", title: "Night (Remix)", artist: "Group", duration: 180),
                    Track(source: source, key: "match", title: "Night", artist: "Group", duration: 183)]
        } resolve: { track, _ in
            if track.source == .soundcloud { throw URLError(.userAuthenticationRequired) }
            XCTAssertEqual(track.key, "match")
            return Stream(url: URL(string: "https://a.vkuseraudio.net/a.m3u8")!, quality: "HLS",
                          headers: ["User-Agent": "RX"])
        }
        guard case .audio(let stream) = try await plan.next(video: false) else { return XCTFail() }
        XCTAssertEqual(stream.matched?.source, .vk)
        XCTAssertEqual(stream.headers["User-Agent"], "RX")
        XCTAssertFalse(stream.cacheable)
        let order = await log.recorded()
        XCTAssertEqual(order, [.yandex, .vk])
    }

    func testFLACIsRetriedOnceWithCompressedQuality() async throws {
        let item = Track(source: .yandex, key: "1", title: "Night", artist: "Group", duration: 180)
        var plan = PlaybackPlan(item, lossless: true, available: []) { _, _ in
            XCTFail(); return []
        } resolve: { _, hifi in
            Stream(url: URL(string: "https://cdn.example.org/song")!, quality: hifi ? "FLAC" : "AAC")
        }
        guard case .audio(let first) = try await plan.next(video: false) else { return XCTFail() }
        guard case .audio(let second) = try await plan.next(video: false) else { return XCTFail() }
        XCTAssertEqual(first.quality, "FLAC")
        XCTAssertEqual(second.quality, "AAC")
        do { _ = try await plan.next(video: false); XCTFail() } catch is RXError {}
    }

    func testPreloadedLastChoiceDoesNotHideVideoAndIsNotResolvedTwice() async throws {
        let video = Track(source: .youtube, key: "abcde123456", title: "Night", artist: "Group", duration: 182)
        let vk = Track(source: .vk, key: "1", title: "Night", artist: "Group", duration: 182)
        let ready = Stream(url: URL(string: "https://cdn.example.org/song")!, quality: "MP3", matched: vk)
        var plan = PlaybackPlan(original, lossless: true, available: [.soundcloud, .youtube, .vk]) { source, _ in
            XCTAssertEqual(source, .youtube)
            return [video]
        } resolve: { _, _ in XCTFail(); return ready }
        XCTAssertNil(plan.usePrepared(ready, video: true))
        guard case .video(let yt) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(yt, video)
        guard case .audio(let stream) = try await plan.next(video: true) else { return XCTFail() }
        XCTAssertEqual(stream.url, ready.url)
    }

    func testCancellationNeverStartsAnotherProvider() async throws {
        let log = LookupLog()
        let input = original
        let job = Task {
            var plan = PlaybackPlan(input, lossless: true, available: [.yandex, .soundcloud]) { provider, _ in
                await log.add(provider)
                try await Task.sleep(for: .seconds(5))
                return []
            } resolve: { _, _ in throw URLError(.badURL) }
            return try await plan.next(video: false)
        }
        for _ in 0..<100 {
            if !(await log.recorded()).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        job.cancel()
        do { _ = try await job.value; XCTFail() } catch is CancellationError {}
        let order = await log.recorded()
        XCTAssertEqual(order, [.yandex])
    }

    func testDeadlineDoesNotWaitForSharedRefresh() async throws {
        let task = Task { try await Task.sleep(for: .seconds(5)) }
        defer { task.cancel() }
        let start = ContinuousClock.now
        do {
            try await CatalogDeadline.run(0.03) { try await task.value }
            XCTFail()
        } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
        XCTAssertTrue(start.duration(to: .now) < .seconds(2))
    }

    func testPublicSpotifyCardAndGuestListingRequireValidMetadata() throws {
        let key = "1234567890123456789012"
        let html = """
        <script id="__NEXT_DATA__" type="application/json">
        {"props":{"pageProps":{"state":{"data":{"entity":{"id":"\(key)","type":"track",
        "uri":"spotify:track:\(key)","title":"Night","duration":187300,"artists":[{"name":"Group"}]}}}}}}
        </script>
        """
        let track = try XCTUnwrap(PublicCatalog.parseEmbed(html, id: key, type: "track").first)
        XCTAssertEqual(track.duration, 187.3, accuracy: 0.001)
        XCTAssertEqual(track.artist, "Group")
        XCTAssertThrowsError(try PublicCatalog.parseEmbed(html, id: "another", type: "track"))
        let path = "/intl-ru/track/" + key
        let row = ["type": "track", "title": "Night", "artist": "Group", "length": "3:07",
                   "href": "https://open.spotify.com" + path]
        var fake = row
        fake["href"] = "https://open.spotify.com.not-spotify.org" + path
        XCTAssertTrue(SpotifyWebSearch.batch([fake]).items.isEmpty)
        let page = SpotifyWebSearch.batch([row, row])
        XCTAssertEqual(page.items.count, 1)
        XCTAssertEqual(page.items.first?.duration, 187)
        XCTAssertEqual(PublicCatalog.seconds("1:01:40"), 3700)
        XCTAssertEqual(PublicCatalog.seconds("3:61"), 0)
    }

    func testSoundCloudPreviewMetadataUsesWholeRecordingForMatching() throws {
        let row: [String: Any] = ["id": 55, "title": "Night", "metadata_artist": "Group",
                                  "duration": 30_000, "full_duration": 182_000]
        let track = try XCTUnwrap(SoundCloud.track(row))
        XCTAssertEqual(track.duration, 182)
        XCTAssertEqual(RecordingMatch.ranked(original, among: [track]), [track])
    }

    func testYouTubeListingIgnoresLiveAndInvalidVideos() throws {
        let html = """
        <script>var ytInitialData = {"contents":{"twoColumnSearchResultsRenderer":{"primaryContents":{
        "sectionListRenderer":{"contents":[{"itemSectionRenderer":{"contents":[
          {"videoRenderer":{"videoId":"abcde123456","title":{"runs":[{"text":"Group - Night"}]},
          "ownerText":{"simpleText":"Group - Topic"},"lengthText":{"simpleText":"3:02"}}},
          {"videoRenderer":{"videoId":"abcde123457","title":{"simpleText":"Live"}}}
        ]}}]}}}}};</script>
        """
        let rows = try PublicCatalog.videoPage(html).items
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(RecordingMatch.ranked(original, among: rows).first?.key, "abcde123456")
        XCTAssertThrowsError(try PublicCatalog.videoPage("<html>Sorry</html>"))
    }
}
