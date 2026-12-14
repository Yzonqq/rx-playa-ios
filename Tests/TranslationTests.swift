import Foundation
import XCTest
@testable import RXPlaya

/// No real URLSession is created in these tests.
private actor TranslationProbe {
    var payloads = [String]()
    var active = 0
    var peak = 0

    func answer(_ request: URLRequest) async throws -> Data {
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "translate.googleapis.com")
        XCTAssertNil(request.url?.query)
        let body = try XCTUnwrap(request.httpBody)
        var fields = URLComponents()
        fields.percentEncodedQuery = String(decoding: body, as: UTF8.self)
        XCTAssertEqual(fields.queryItems?.first(where: { $0.name == "sl" })?.value, "auto")
        XCTAssertEqual(fields.queryItems?.first(where: { $0.name == "tl" })?.value, "ru")
        let text = try XCTUnwrap(fields.queryItems?.first(where: { $0.name == "q" })?.value)
        payloads.append(text)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        try await Task.sleep(nanoseconds: 10_000_000)
        let translated = text.replacingOccurrences(of: "Verse", with: "Куплет")
            .replacingOccurrences(of: "One", with: "Один")
            .replacingOccurrences(of: "Two", with: "Два")
        return try JSONSerialization.data(withJSONObject: [[[translated]], NSNull(), "en"] as [Any])
    }
}

final class TranslationTests: XCTestCase {
    func testPreservesTimesAndBlanksAcrossCacheHits() async throws {
        let probe = TranslationProbe()
        let translator = LyricTranslator { request in try await probe.answer(request) }
        let source = LyricsResult(lines: [
            LyricLine(time: nil, text: "[Verse]"),
            LyricLine(time: 1.01, text: "One + Two"),
            LyricLine(time: 8.90, text: ""),
            LyricLine(time: 12.02, text: "Two")
        ], provider: .unison)
        let first = try await translator.translate(source, to: "ru-RU")
        XCTAssertEqual(first.provider, source.provider)
        XCTAssertEqual(first.lines.map(\.time), source.lines.map(\.time))
        XCTAssertEqual(first.lines.map(\.text), ["[Куплет]", "Один + Два", "", "Два"])
        let changed = LyricsResult(lines: source.lines.map { LyricLine(time: 50, text: $0.text) },
                                   provider: source.provider)
        let second = try await translator.translate(changed, to: "ru")
        XCTAssertEqual(second.lines.first?.time, 50)
        XCTAssertEqual(second.lines.map(\.text), first.lines.map(\.text))
        let requests = await probe.payloads
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first, "Verse\n\u{E000}0001\u{E001}\nOne + Two\n\u{E000}0002\u{E001}\nTwo")
        XCTAssertEqual(source.lines[1].text, "One + Two")
    }

    func testWrongCountOrReorderedSlotsRejectsWholeResponse() async throws {
        let source = LyricsResult(lines: [LyricLine(time: 1, text: "One"), LyricLine(time: 2, text: "Two")],
                                  provider: .lrclib)
        for text in ["Один", "Два\u{E000}0002\u{E001}Один", "Один\u{E000}0001\u{E001}Два\nТри"] {
            let translator = LyricTranslator { _ in
                try JSONSerialization.data(withJSONObject: [[[text]], NSNull(), "en"] as [Any])
            }
            do {
                _ = try await translator.translate(source, to: "ru")
                XCTFail("Partial translation unexpectedly accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Строки"))
            }
        }
    }

    func testNoTranslationNeededForMatchingLanguageAndAliases() async {
        XCTAssertEqual(LyricTranslator.canonical("iw_IL"), "he")
        XCTAssertEqual(LyricTranslator.canonical("in-ID"), "id")
        let translator = LyricTranslator { _ in Data(#"[[["One"]],null,"en"]"#.utf8) }
        let result = LyricsResult(lines: [LyricLine(time: nil, text: "One")], provider: .unison)
        do {
            _ = try await translator.translate(result, to: "en-US")
            XCTFail("Expected same-language feedback")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("уже"))
        }
    }

    func testLongLyricsUseAtMostTwoShortRequestsAtOnce() async throws {
        let probe = TranslationProbe()
        let translator = LyricTranslator { request in try await probe.answer(request) }
        let lines = (1...6).map { i in LyricLine(time: Double(i), text: "One" + String(repeating: "A", count: 2_000)) }
        let result = try await translator.translate(LyricsResult(lines: lines, provider: .lrclib), to: "ru")
        let requests = await probe.payloads
        let peak = await probe.peak
        XCTAssertEqual(requests.count, 6)
        XCTAssertTrue(requests.allSatisfy { $0.utf16.count <= 3_500 })
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertEqual(result.lines.map(\.time), lines.map(\.time))
    }
}
