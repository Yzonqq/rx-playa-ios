import AVFoundation
import Foundation
import XCTest
@testable import RXPlaya

final class AudioTests: XCTestCase {
    func testRateAndEqualizerBounds() {
        XCTAssertEqual(AudioEngine.validRate(.nan), 1)
        XCTAssertEqual(AudioEngine.validRate(0), 0.5)
        XCTAssertEqual(AudioEngine.validRate(3), 2)
        XCTAssertEqual(Equalizer.manual([.infinity, -16, 20, -3]), [0, -12, 12, -3, 0, 0, 0])
        XCTAssertEqual(Equalizer.Tone(tilt: 10, mid: -9).levels, [-6, -6, 6])
        XCTAssertEqual(Equalizer.frequencies, [60, 150, 400, 1_000, 2_500, 6_000, 14_000])
        let q = Array(repeating: 1.0, count: 7)
        for preset in Equalizer.presets {
            XCTAssertEqual(preset.bands.count, 7)
            let value = Equalizer.compensation(preset.bands, q: q)
            XCTAssertTrue(value.isFinite)
            XCTAssertLessThanOrEqual(value, 0)
        }
        XCTAssertEqual(Equalizer.compensation([0, 0, 0, 0, 0, 0, 0], q: q), 0)
        XCTAssertLessThan(Equalizer.compensation([0, 0, 0, 6, 6, 0, 0], q: q), -3)
    }

    func testPersistedNamesCannotEscapeApplicationMusicDirectory() {
        for name in ["", "/", "../private", "foo/bar", "..", "."] {
            let item = Track(source: .local, key: "t", title: "", artist: "",
                             localFile: name, localCover: name)
            XCTAssertNil(LocalFiles.audioURL(item))
            XCTAssertNil(LocalFiles.coverURL(item))
        }
    }

    func testIdentifyDownloadedFilesWithoutExtension() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for (prefix, expected) in [("fLaC", "flac"), ("RIFF0000WAVE", "wav"),
                                   ("RF64xxxxWAVE", "wav"), ("BW64xxxxWAVE", "wav"), ("caff", "caf"),
                                   ("ID3", "mp3"), ("0000ftyp", "m4a")] {
            try Data(prefix.utf8).write(to: url)
            XCTAssertEqual(try LocalFiles.audioExtension(of: url, hint: "tmp"), expected)
        }
        try Data("<html>".utf8).write(to: url)
        XCTAssertThrowsError(try LocalFiles.audioExtension(of: url, hint: "tmp"))
    }

    func testVorbisCommentsAndTruncatedPictures() {
        let tag = Data("Title=Волна".utf8)
        var metadata = Data([0, 0, 0, 0, 1, 0, 0, 0, UInt8(tag.count), 0, 0, 0])
        metadata.append(tag)
        XCTAssertEqual(FLACTags.comments(metadata)["TITLE"], "Волна")
        metadata[8] = 255
        XCTAssertTrue(FLACTags.comments(metadata).isEmpty)
        XCTAssertNil(FLACTags.picture(Data(repeating: 255, count: 8)))
        var picture = Data([0, 0, 0, 3])
        picture.append(Data(repeating: 0, count: 24))
        picture.append(Data([0, 0, 0, 2, 0xff, 0xd8]))
        XCTAssertEqual(FLACTags.picture(picture)?.bytes, Data([0xff, 0xd8]))
    }

    func testLateVorbisTitleStillFitsWithinTheMetadataBudget() {
        // 4096 empty entries followed by one real tag.
        var metadata = Data([0, 0, 0, 0, 1, 16, 0, 0])
        metadata.append(Data(repeating: 0, count: 4 * 4_096))
        let tag = Data("TITLE=Порт".utf8)
        metadata.append(Data([UInt8(tag.count), 0, 0, 0]))
        metadata.append(tag)
        XCTAssertEqual(FLACTags.comments(metadata)["TITLE"], "Порт")
    }

    func testImportCopiesAndDeduplicatesByContent() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Волна.wav")
        let bytes = Self.wavFixture()
        try bytes.write(to: source)
        let first = try await LocalFiles.importFile(source)
        defer { try? LocalFiles.remove(first) }
        let renamed = folder.appendingPathComponent("session.tmp")
        try FileManager.default.moveItem(at: source, to: renamed)
        let second = try await LocalFiles.importFile(renamed)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(first.localFile, second.localFile)
        XCTAssertEqual(first.title, "Волна")
        XCTAssertEqual(first.duration, 1, accuracy: 0.01)
        XCTAssertEqual(first.source, .local)
        let file = try XCTUnwrap(LocalFiles.audioURL(second))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testURLFreshnessUsesTheEarliestExplicitDeadlineAndLocalFilesDoNotExpire() throws {
        let issued = Date(timeIntervalSince1970: 1_800_000_000)
        let opaque = try XCTUnwrap(URL(string: "https://audio.example.invalid/ticket/opaque"))
        let signed = try XCTUnwrap(URL(string: "https://audio.example.invalid/song?Expires=1800000090&exp=1800000030000"))
        XCTAssertEqual(StreamPreloader.deadline(for: opaque, issued: issued), issued.addingTimeInterval(45))
        XCTAssertEqual(StreamPreloader.deadline(for: signed, issued: issued), issued.addingTimeInterval(25))
        XCTAssertEqual(StreamPreloader.deadline(for: URL(fileURLWithPath: "/song.wav"), issued: issued), .distantFuture)
    }

    @MainActor
    func testMediaPlayerDoesNotForwardCredentialsOrAutoplay() throws {
        let http = try XCTUnwrap(URL(string: "http://audio.example.invalid/test"))
        let https = try XCTUnwrap(URL(string: "https://audio.example.invalid/test"))
        XCTAssertThrowsError(try StreamPreloader.makePlayer(for: Stream(url: http)))
        XCTAssertThrowsError(try StreamPreloader.makePlayer(
            for: Stream(url: https, headers: ["Authorization": "example"])
        ))
        let url = try Self.temporaryWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let player = try StreamPreloader.makePlayer(for: Stream(url: url))
        XCTAssertEqual(player.rate, 0)
        XCTAssertEqual(player.currentItem?.preferredPeakBitRate, 0)
        player.replaceCurrentItem(with: nil)
    }

    @MainActor
    func testPreparesOnlyThreeDistinctTracksAndHandsOffEachPCMHeadOnce() async throws {
        let url = try Self.temporaryWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let requests = ResolutionLog()
        let preloader = StreamPreloader { track, quality in
            await requests.record(track.key, lossless: quality)
            return Stream(url: url, quality: "WAV")
        }
        defer { preloader.cancel() }
        let tracks = ["A", "A", "B", "C", "D"].map { Track(source: .local, key: $0, title: $0, artist: "") }
        let catalog = Catalog()
        preloader.schedule(tracks, lossless: true, catalog: catalog)
        for track in tracks.unique().prefix(3) {
            let stream = try await preloader.stream(for: track, lossless: true, catalog: catalog)
            let prepared = try XCTUnwrap(preloader.take(stream, track: track))
            let local = try XCTUnwrap(prepared.local)
            XCTAssertEqual(local.file.length, 44_100)
            XCTAssertEqual(local.head.frameLength, 32_768)
            XCTAssertNil(prepared.player)
            XCTAssertNil(preloader.take(stream, track: track))
        }
        let actual = await requests.calls
        XCTAssertEqual(actual.sorted(), ["A-lossless", "B-lossless", "C-lossless"])
    }

    @MainActor
    func testQueuePreservesValidWorkAndQualitySwitchReplacesIt() async throws {
        let url = try Self.temporaryWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let requests = ResolutionLog()
        let preloader = StreamPreloader { track, lossless in
            await requests.record(track.key, lossless: lossless)
            return Stream(url: url, quality: lossless ? "FLAC" : "AAC")
        }
        defer { preloader.cancel() }
        let a = Track(source: .local, key: "A", title: "Трек", artist: "")
        let catalog = Catalog()
        for quality in [true, true, false] {
            preloader.schedule([a], lossless: quality, catalog: catalog)
            let result = try await preloader.stream(for: a, lossless: quality, catalog: catalog)
            XCTAssertEqual(result.quality, quality ? "FLAC" : "AAC")
        }
        preloader.schedule([], lossless: false, catalog: catalog)
        XCTAssertNil(preloader.take(Stream(url: url, quality: "AAC"), track: a))
        let actual = await requests.calls
        XCTAssertEqual(actual, ["A-lossless", "A-standard"])
    }

    @MainActor
    func testRemovingTrackCancelsSpeculativeResolution() async {
        let started = expectation(description: "Resolver started")
        let cancelled = expectation(description: "Resolver cancelled")
        let preloader = StreamPreloader { _, _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(60)) }
            catch { cancelled.fulfill(); throw error }
            throw URLError(.timedOut)
        }
        let a = Track(source: .local, key: "A", title: "", artist: "")
        preloader.schedule([a], lossless: true, catalog: Catalog())
        await fulfillment(of: [started], timeout: 3)
        preloader.schedule([], lossless: true, catalog: Catalog())
        await fulfillment(of: [cancelled], timeout: 3)
    }

    @MainActor
    func testExpiredSpeculativeStreamIsResolvedAgainBeforePlayback() async throws {
        let expired = try XCTUnwrap(URL(string: "https://audio.example.invalid/song?expire=1500000000"))
        let url = try Self.temporaryWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let requests = ResolutionLog()
        let preloader = StreamPreloader { track, quality in
            await requests.record(track.key, lossless: quality)
            let calls = await requests.calls
            return Stream(url: calls.count == 1 ? expired : url)
        }
        defer { preloader.cancel() }
        let track = Track(source: .local, key: "A", title: "Песня", artist: "")
        let catalog = Catalog()
        preloader.schedule([track], lossless: true, catalog: catalog)
        let result = try await preloader.stream(for: track, lossless: true, catalog: catalog)
        XCTAssertEqual(result.url, url)
        let calls = await requests.calls
        XCTAssertEqual(calls.count, 2)
    }

    private static func temporaryWave() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try wavFixture().write(to: file)
        return file
    }

    // One second, 16-bit mono PCM, 44.1 kHz. A random leading sample makes
    // this fixture unique to the test run without requiring an audio device.
    private static func wavFixture() -> Data {
        var bytes = Data("RIFF".utf8)
        func write<T: FixedWidthInteger>(_ n: T) {
            var value = n.littleEndian
            withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
        }
        write(UInt32(88_200 + 36))
        bytes.append(Data("WAVEfmt ".utf8))
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(1))
        write(UInt32(44_100))
        write(UInt32(88_200))
        write(UInt16(2))
        write(UInt16(16))
        bytes.append(Data("data".utf8))
        write(UInt32(88_200))
        write(UInt16.random(in: 1...UInt16.max))
        bytes.append(Data(repeating: 0, count: 88_198))
        return bytes
    }
}

private actor ResolutionLog {
    private(set) var calls: [String] = []
    func record(_ key: String, lossless: Bool) {
        calls.append(key + (lossless ? "-lossless" : "-standard"))
    }
}
