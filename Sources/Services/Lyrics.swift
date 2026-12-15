import Foundation
import CryptoKit

enum LyricProvider: String, CaseIterable, Identifiable, Sendable {
    case betterLyrics = "BetterLyrics"
    case lyricsPlus = "LyricsPlus"
    case lrclib = "LRCLIB"
    case unison = "Unison"
    case portato = "BetterLyrics Portato"
    case lrcRed = "lrc.red"
    case bini = "BiniLyrics"
    var id: String { rawValue }
}

struct LyricLine: Equatable, Sendable {
    let time: Double?
    let text: String
}

struct LyricsResult: Equatable, Sendable {
    let lines: [LyricLine]
    let provider: LyricProvider
    var timed: Bool { lines.contains { ($0.time ?? 0) > 0 } }
}

/// One budget for all stores, including provider retries and mirror requests.
/// A cancelled waiter leaves the queue without consuming a permit.
private actor LyricBudget {
    static let shared = LyricBudget()
    private let maximum: Int
    private var running = 0
    init(maximum: Int = 4) { self.maximum = maximum }
    private var waiting: [(id: UUID, resume: CheckedContinuation<Bool, Never>)] = []

    private func acquire() async -> Bool {
        guard !Task.isCancelled else { return false }
        if running < maximum {
            running += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiting.append((id, continuation)) }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let i = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: i).resume.resume(returning: false)
    }

    func run(_ request: URLRequest, load: LyricsStore.Loader) async throws -> Data {
        guard await acquire() else { throw CancellationError() }
        defer {
            if waiting.isEmpty { running -= 1 }
            else { waiting.removeFirst().resume.resume(returning: true) }
        }
        try Task.checkCancellation()
        return try await load(request)
    }
}

/// A synchronous, bounded read path lets the player show a cached lyric before
/// the first render, even while the previous provider tasks are winding down.
private final class LyricCache<Key: Hashable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Key: LyricsResult] = [:]
    private var order: [Key] = []

    func read(_ key: Key) -> LyricsResult? {
        lock.lock()
        defer { lock.unlock() }
        guard let hit = values[key] else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return hit
    }

    func write(_ value: LyricsResult, for key: Key) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > 120 { values.removeValue(forKey: order.removeFirst()) }
    }
}

actor LyricsStore {
    typealias Loader = @Sendable (URLRequest) async throws -> Data
    private typealias Row = [String: Any]
    private struct Key: Hashable {
        let id: String
        let title: String
        let artist: String
        let album: String
        let duration: Double
        let isrc: String?
        let provider: LyricProvider?
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 6
        config.timeoutIntervalForRequest = 6
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    private static let mirrors = [
        "lyricsplus.prjktla.my.id", "lyricsplus.atomix.one", "lyricsplus.binimum.org",
        "lyricsplus.prjktla.workers.dev", "lyricsplus-seven.vercel.app", "lyrics-plus-backend.vercel.app"
    ]
    private var lastMirror: String?
    private nonisolated let results = LyricCache<Key>()
    private var active: Task<LyricsResult?, Never>?
    private var generation = UUID()
    private let loader: Loader

    init(loader: @escaping Loader = { request in
        let (data, response) = try await LyricsStore.session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 2_000_000 else { throw URLError(.badServerResponse) }
        return data
    }) {
        self.loader = loader
    }

    private nonisolated func cacheKey(_ track: Track, _ selection: LyricProvider?) -> Key {
        Key(id: track.id, title: track.title, artist: track.artist, album: track.album,
            duration: track.duration.rounded(), isrc: track.isrc, provider: selection)
    }

    nonisolated func cached(_ track: Track, only: LyricProvider? = nil) -> LyricsResult? {
        results.read(cacheKey(track, only))
    }

    func lookup(_ track: Track, only: LyricProvider? = nil, reload: Bool = false) async -> LyricsResult? {
        guard !Task.isCancelled else { return nil }
        let ticket = UUID()
        generation = ticket
        active?.cancel()
        active = nil
        guard !track.title.trimmed.isEmpty else { return nil }
        let key = cacheKey(track, only)
        if !reload, let result = results.read(key) { return result }
        let job = Task { await self.search(track, only: only) }
        active = job
        let result = await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
        guard ticket == generation else { return nil }
        active = nil
        guard !Task.isCancelled, let result else { return nil }
        results.write(result, for: key)
        return result
    }

    private func search(_ track: Track, only: LyricProvider?) async -> LyricsResult? {
        var order = only.map { [$0] } ?? LyricProvider.allCases
        if only == nil, Self.isrc(track.isrc) != nil {
            order.removeAll { $0 == .lrcRed }
            order.insert(.lrcRed, at: 0)
        }
        return await withTaskGroup(of: LyricsResult?.self) { group in
            var next = 0
            var fallback: LyricsResult?
            // Start the next provider only when a previous one returned no timing.
            for provider in order.prefix(4) {
                group.addTask { await self.fetch(track, from: provider) }
                next += 1
            }
            for await answer in group {
                guard !Task.isCancelled else { group.cancelAll(); return nil }
                if let answer {
                    if answer.timed {
                        group.cancelAll()
                        return answer
                    }
                    if fallback == nil { fallback = answer }
                }
                if next < order.count {
                    let provider = order[next]
                    group.addTask { await self.fetch(track, from: provider) }
                    next += 1
                }
            }
            return fallback
        }
    }

    private func data(_ endpoint: String, _ fields: [String: String] = [:]) async -> Data? {
        guard !Task.isCancelled, var parts = URLComponents(string: endpoint),
              parts.scheme == "https" else { return nil }
        if !fields.isEmpty {
            parts.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            let escaped = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            parts.percentEncodedQuery = escaped
        }
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("RXMusic", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, application/ttml+xml, text/plain", forHTTPHeaderField: "Accept")
        let bytes = try? await LyricBudget.shared.run(request, load: loader)
        return Task.isCancelled ? nil : bytes
    }

    private static func clean(_ name: String) -> String {
        let value = name.components(separatedBy: " | ")[0].replacingOccurrences(
            of: #"(?i)[(\[]\s*(official|from|feat\.?|lyrics?|audio|video)[^)\]]*[)\]]"#,
            with: "", options: .regularExpression).trimmed
        return value.isEmpty ? name : value
    }

    private func fetch(_ track: Track, from provider: LyricProvider) async -> LyricsResult? {
        guard !Task.isCancelled else { return nil }
        let title = Self.clean(track.title)
        let artist = Self.clean(track.artist)
        let seconds = track.duration > 0 ? String(Int(min(track.duration, 86_400_000))) : nil
        let album: String? = track.album.trimmed.isEmpty ? nil : track.album.trimmed
        var standard = ["artist": artist]
        standard["album"] = album
        standard["duration"] = seconds
        var lines = [LyricLine]()
        switch provider {
        case .lrclib:
            let base = "https://lrclib.net/api/"
            let names = ["track_name": title, "artist_name": artist]
            var exact = names
            exact["album_name"] = album
            exact["duration"] = seconds
            if let body = await data(base + "get", exact) {
                lines = LyricParser.lrclib(body, seconds: track.duration)
            }
            if !lines.contains(where: { $0.time != nil }),
               let body = await data(base + "search", names) {
                let found = LyricParser.lrclib(body, seconds: track.duration)
                if !found.isEmpty { lines = found }
            }
        case .betterLyrics, .portato:
            var params = ["s": title, "a": artist]
            params["al"] = album
            params["d"] = seconds
            let path = provider == .portato ? "qq/getLyrics" : "getLyrics"
            if let body = await data("https://lyrics-api.boidu.dev/" + path, params) {
                lines = LyricParser.document(body)
            }
        case .unison:
            standard["song"] = title
            if let body = await data("https://unison.boidu.dev/lyrics", standard),
               let row = (try? JSONSerialization.jsonObject(with: body)) as? Row,
               row["success"] as? Bool == true {
                lines = LyricParser.document(body)
            }
        case .lyricsPlus:
            standard["title"] = title
            standard["isrc"] = Self.isrc(track.isrc)
            lines = await plus(standard)
        case .lrcRed, .bini:
            standard["track"] = title
            lines = await recording(track, from: provider, params: standard)
        }
        guard !Task.isCancelled, !lines.isEmpty else { return nil }
        return LyricsResult(lines: lines, provider: provider)
    }

    private func plus(_ fields: [String: String]) async -> [LyricLine] {
        let candidates = [lastMirror].compactMap { $0 } + Self.mirrors.filter { $0 != lastMirror }
        // All mirrors pass through the same four slots as the other providers.
        return await withTaskGroup(of: (String, [LyricLine]).self) { group in
            for host in candidates {
                group.addTask {
                    guard let body = await self.data("https://\(host)/v2/lyrics/get", fields)
                    else { return (host, []) }
                    return (host, LyricParser.plus(body))
                }
            }
            for await (host, lines) in group where !lines.isEmpty {
                group.cancelAll()
                lastMirror = host
                return lines
            }
            return []
        }
    }

    private static func isrc(_ raw: String?) -> String? {
        guard let code = raw?.uppercased().replacingOccurrences(of: "-", with: ""),
              code.range(of: #"^[A-Z]{2}[A-Z0-9]{3}[0-9]{7}$"#, options: .regularExpression) != nil
        else { return nil }
        return code
    }

    private func recording(_ track: Track, from provider: LyricProvider,
                           params: [String: String]) async -> [LyricLine] {
        let known = Self.isrc(track.isrc)
        if provider == .lrcRed, let known, let body = await data("https://lrc.red/s/\(known).ttml") {
            let lines = LyricParser.document(body)
            if !lines.isEmpty { return lines }
        }
        let bini = provider == .bini
        let endpoint = bini ? "https://lyrics-api.binimum.org/" : "https://lrc.red/search.json"
        let query = bini ? (known.map { ["isrc": $0] } ?? params) : ["q": track.title + " " + track.artist]
        guard let body = await data(endpoint, query),
              let json = (try? JSONSerialization.jsonObject(with: body)) as? Row,
              let rows = json[bini ? "results" : "hits"] as? [Row] else { return [] }
        var best: (isrc: String, difference: Double)?
        for row in rows {
            guard let code = Self.isrc(row["isrc"] as? String) else { continue }
            if !bini && code == known { continue }
            let seconds = (row["duration"] as? NSNumber)?.doubleValue ?? 0
            let distance = seconds > 0 && track.duration > 0 ? abs(seconds - track.duration) : 0
            if code != known {
                guard distance <= 5,
                      let name = row[bini ? "track_name" : "title"] as? String,
                      Self.clean(name).folded == Self.clean(track.title).folded,
                      let artist = row[bini ? "artist_name" : "artist"] as? String,
                      artist.folded == track.artist.folded else { continue }
            }
            if distance < (best?.difference ?? .infinity) { best = (code, distance) }
        }
        guard let selected = best?.isrc,
              let xml = await data("https://lrc.red/s/\(selected).ttml") else { return [] }
        return LyricParser.document(xml)
    }
}

enum LyricParser {
    private typealias Row = [String: Any]

    private static func milliseconds(_ value: Any?) -> Double? {
        guard let number = (value as? NSNumber)?.doubleValue, number.isFinite, number >= 0 else { return nil }
        return number / 1000
    }

    static func plus(_ data: Data) -> [LyricLine] {
        guard let row = (try? JSONSerialization.jsonObject(with: data)) as? Row,
              let items = row["lyrics"] as? [Row] else { return [] }
        return items.compactMap { item -> LyricLine? in
            let parts = item["syllabus"] as? [Row] ?? []
            let syllables = parts.compactMap { $0["text"] as? String }.joined().trimmed
            let text = syllables.isEmpty ? (item["text"] as? String)?.trimmed ?? "" : syllables
            guard !text.isEmpty else { return nil }
            let times = [milliseconds(item["time"]), milliseconds(parts.first?["time"])]
            return LyricLine(time: times.compactMap { $0 }.min(), text: text)
        }.sorted { ($0.time ?? .infinity) < ($1.time ?? .infinity) }
    }

    static func lrclib(_ data: Data, seconds: Double) -> [LyricLine] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let rows: [Row]
        if let one = json as? Row { rows = [one] }
        else { rows = json as? [Row] ?? [] }
        func distance(_ row: Row) -> Double {
            guard seconds > 0 else { return 0 }
            guard let duration = (row["duration"] as? NSNumber)?.doubleValue else { return .infinity }
            return abs(duration - seconds)
        }
        let ranked = rows.sorted { distance($0) < distance($1) }
        for field in ["syncedLyrics", "plainLyrics"] {
            for row in ranked where !Task.isCancelled {
                guard let text = row[field] as? String else { continue }
                let lines = parse(text)
                if !lines.isEmpty { return lines }
            }
        }
        return []
    }

    static func document(_ data: Data) -> [LyricLine] {
        guard let string = String(data: data, encoding: .utf8), !Task.isCancelled else { return [] }
        let clean = string.replacingOccurrences(of: "\u{FEFF}", with: "").trimmed
        guard let value = extract(clean, depth: 0) else { return [] }
        return parse(value)
    }

    private static func extract(_ item: Any, depth: Int) -> String? {
        guard depth < 8 else { return nil }
        if let string = item as? String {
            let text = string.trimmed
            guard !text.isEmpty else { return nil }
            if ["{", "[", "\""].contains(String(text.prefix(1))),
               let json = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) {
                return extract(json, depth: depth + 1)
            }
            return text
        }
        if let list = item as? [Any] {
            let parts = list.compactMap { extract($0, depth: depth + 1) }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        guard let row = item as? Row, row["isError"] as? Bool != true,
              row["success"] as? Bool != false, row["ok"] as? Bool != false,
              row["error"] as? Bool != true, (row["error"] as? String)?.isEmpty != false else { return nil }
        let fields = ["ttml", "ttmlContent", "syncedLyrics", "lrc", "lyrics", "plainLyrics", "content",
                      "text", "line", "lines", "lyric", "data", "result", "response", "metadata", "words"]
        for field in fields {
            if let nested = row[field], let value = extract(nested, depth: depth + 1) { return value }
        }
        return nil
    }

    private static func entities(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    }

    private static let stamp = try? NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]|\[(\d{1,8}),\d{1,8}\]"#
    )
    private static let replaceWordTime = try? NSRegularExpression(
        pattern: #"<(?:R|\d{1,3}:\d{2}(?:[.:]\d{1,3})?)>|\(\d{1,8},\d{1,8}(?:,\d{1,8})?\)"#
    )

    private static func component(_ index: Int, of match: NSTextCheckingResult, in line: NSString) -> String {
        let part = match.range(at: index)
        guard part.location != NSNotFound else { return "" }
        return line.substring(with: part)
    }

    private static func timestamp(_ match: NSTextCheckingResult, in line: NSString) -> Double {
        if let milliseconds = Double(component(4, of: match, in: line)) {
            return milliseconds / 1_000
        }
        let minutes = Double(component(1, of: match, in: line)) ?? 0
        let seconds = Double(component(2, of: match, in: line)) ?? 0
        let fraction = Double("0." + component(3, of: match, in: line)) ?? 0
        return minutes * 60 + seconds + fraction
    }

    static func parse(_ raw: String) -> [LyricLine] {
        var text = raw.trimmed
        if text.contains("&lt;tt") { text = entities(text) }
        if text.hasPrefix("<") {
            if let range = text.range(of: #"(?i)(?<=LyricContent=")[^"]+"#, options: .regularExpression) {
                text = entities(String(text[range]))
            } else {
                return TTMLReader.read(text)
            }
        }
        if text.hasPrefix("{") || text.isEmpty || text.lowercased() == "null" ||
            text.range(of: #"(?i)^(error\b|lyrics? (unavailable|not found))"#, options: .regularExpression) != nil {
            return []
        }
        guard let stamp, let replaceWordTime else { return [] }
        var plain: [LyricLine] = []
        var synced: [LyricLine] = []
        var offset = 0.0
        for row in text.split(whereSeparator: \.isNewline) {
            if Task.isCancelled { return [] }
            let line = String(row).trimmed
            if line.lowercased().hasPrefix("[offset:"), line.hasSuffix("]") {
                if let ms = Double(String(line.dropFirst(8).dropLast()).trimmed), ms.isFinite {
                    offset = ms / 1_000
                }
                continue
            }
            let range = NSRange(line.startIndex..., in: line)
            let stamps = stamp.matches(in: line, range: range)
            guard let last = stamps.last else {
                if !line.isEmpty, line.range(of: #"^\[[a-zA-Z]+:.*\]$"#, options: .regularExpression) == nil {
                    plain.append(LyricLine(time: nil, text: entities(line)))
                }
                continue
            }
            let source = line as NSString
            let body = source.substring(from: NSMaxRange(last.range))
            let bodyRange = NSRange(body.startIndex..., in: body)
            let clean = replaceWordTime.stringByReplacingMatches(in: body, range: bodyRange, withTemplate: "").trimmed
            guard !clean.isEmpty else { continue }
            let words = entities(clean)
            for match in stamps {
                if Task.isCancelled { return [] }
                let seconds = timestamp(match, in: source)
                synced.append(LyricLine(time: seconds, text: words))
            }
        }
        guard !synced.isEmpty else { return plain }
        // An offset may be the last tag in the document. Apply it in place
        // once all rows have been read, before ordering clipped timestamps.
        if offset != 0 {
            for index in synced.indices {
                if Task.isCancelled { return [] }
                let row = synced[index]
                let shifted = max(0, (row.time ?? 0) + offset)
                synced[index] = LyricLine(time: shifted, text: row.text)
            }
        }
        synced.sort { ($0.time ?? 0) < ($1.time ?? 0) }
        return synced
    }
}

/// Parsing XML preserves spacing and punctuation across nested word spans.
private final class TTMLReader: NSObject, XMLParserDelegate {
    private var lines = [LyricLine]()
    private var buffer: String?
    private var time: Double?

    static func read(_ xml: String) -> [LyricLine] {
        guard !xml.localizedCaseInsensitiveContains("<!DOCTYPE"),
              xml.range(of: #"<(?:\w+:)?tt(?:\s|>)"#, options: .regularExpression) != nil else { return [] }
        let parser = XMLParser(data: Data(xml.utf8))
        let reader = TTMLReader()
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        guard parser.parse() else { return [] }
        return reader.lines.sorted { ($0.time ?? .infinity) < ($1.time ?? .infinity) }
    }

    private static func parseTime(_ value: String) -> Double? {
        let scale = value.hasSuffix("ms") ? 1_000.0 : 1.0
        let trimmed = value.hasSuffix("ms") ? String(value.dropLast(2)) :
            (value.hasSuffix("s") ? String(value.dropLast()) : value)
        let fields = trimmed.split(separator: ":")
        guard !fields.isEmpty, fields.count <= 3 else { return nil }
        var seconds = 0.0
        for field in fields {
            guard let component = Double(field), component >= 0 else { return nil }
            seconds = seconds * 60 + component
        }
        return seconds.isFinite ? seconds / scale : nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if Task.isCancelled { parser.abortParsing(); return }
        if elementName == "p" {
            buffer = ""
            time = attributeDict["begin"].flatMap(Self.parseTime)
        } else if buffer != nil, elementName == "br" {
            buffer?.append("\n")
        } else if buffer != nil, time == nil {
            time = attributeDict["begin"].flatMap(Self.parseTime)
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer?.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { buffer?.append(text) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        guard elementName == "p", let text = buffer?.trimmed else { return }
        if !text.isEmpty { lines.append(LyricLine(time: time, text: text)) }
        buffer = nil
        time = nil
    }
}

/// Called only from the user's translation action. Original text and timecodes
/// stay with the caller. Only nonempty lyric text is included in the POST body.
actor LyricTranslator {
    private struct Slot: Sendable {
        let index: Int
        let text: String
        let section: Bool
    }

    private struct Answer: Sendable {
        let index: Int
        let language: String
        let weight: Int
        let words: [String]
    }

    private static let budget = LyricBudget(maximum: 2)
    private static let failure = RXError.message("Не удалось перевести текст. Проверьте соединение и повторите попытку.")
    private static let mismatch = RXError.message("Строки перевода не совпали с оригиналом. Сохранён исходный текст.")
    private static let maximumBytes = 2 * 1024 * 1024
    private let loader: LyricsStore.Loader
    private let directory: URL?
    private var cache = [String: [String]]()
    private var recency = [String]()

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 12
        configuration.timeoutIntervalForRequest = 12
        let session = URLSession(configuration: configuration)
        loader = { request in
            let (bytes, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  bytes.count <= 1_000_000 else { throw Self.failure }
            return bytes
        }
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("RXTranslations-v1", isDirectory: true)
    }

    /// Injected loaders keep unit-test fixtures entirely in memory.
    init(loader: @escaping LyricsStore.Loader) {
        self.loader = loader
        directory = nil
    }

    static func canonical(_ language: String) -> String {
        let base = language.trimmed.lowercased().replacingOccurrences(of: "_", with: "-")
            .components(separatedBy: "-")[0]
        return ["iw": "he", "in": "id", "ji": "yi"][base] ?? base
    }

    func translate(_ source: LyricsResult, to language: String) async throws -> LyricsResult {
        try Task.checkCancellation()
        let target = Self.canonical(language)
        guard target.range(of: #"^[a-z]{2,3}$"#, options: .regularExpression) != nil else {
            throw RXError.message("Выберите язык перевода.")
        }
        var slots = [Slot]()
        for (index, line) in source.lines.enumerated() {
            let text = line.text.trimmed
            guard !text.isEmpty else { continue }
            let section = text.hasPrefix("[") && text.hasSuffix("]") && text.count > 2
            let content = section ? String(text.dropFirst().dropLast()).trimmed : text
            guard !content.isEmpty, !content.contains("\u{E000}"), !content.contains("\u{E001}"),
                  content.utf16.count <= 3_500 else { throw Self.mismatch }
            slots.append(Slot(index: index, text: content, section: section))
        }
        guard !slots.isEmpty else { throw RXError.message("В этом тексте нечего переводить.") }

        let input = try JSONEncoder().encode([target, source.provider.rawValue] + slots.map(\.text))
        let key = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        let words: [String]
        if let hit = cache[key] ?? read(key), hit.count == slots.count, hit.allSatisfy({ !$0.trimmed.isEmpty }) {
            words = hit
            remember(hit, key: key)
        } else {
            do {
                words = try await translateBatches(slots.map(\.text), target: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as RXError {
                throw error
            } catch {
                try Task.checkCancellation()
                throw Self.failure
            }
            try Task.checkCancellation()
            guard words.count == slots.count else { throw Self.mismatch }
            remember(words, key: key)
            write(words, key: key)
        }

        try Task.checkCancellation()
        var lines = source.lines
        for (slot, word) in zip(slots, words) {
            let content = slot.section ? "[\(word)]" : word
            lines[slot.index] = LyricLine(time: source.lines[slot.index].time, text: content)
        }
        return LyricsResult(lines: lines, provider: source.provider)
    }

    private static func marker(_ index: Int) -> String {
        "\u{E000}" + String(format: "%04d", index) + "\u{E001}"
    }

    private func translateBatches(_ slots: [String], target: String) async throws -> [String] {
        var batches = [[String]]()
        var current = [String]()
        var length = 0
        for text in slots {
            if !current.isEmpty, length + 8 + text.utf16.count > 3_500 {
                batches.append(current)
                current = []
                length = 0
            }
            length += (current.isEmpty ? 0 : 8) + text.utf16.count
            current.append(text)
        }
        if !current.isEmpty { batches.append(current) }
        let load = loader
        var output = [String]()
        var weights = [String: Int]()
        for start in stride(from: 0, to: batches.count, by: 2) {
            try Task.checkCancellation()
            let pair = try await withThrowingTaskGroup(of: Answer.self) { group in
                for index in start..<min(start + 2, batches.count) {
                    let batch = batches[index]
                    group.addTask { try await Self.translateBatch(batch, index: index, target: target, load: load) }
                }
                var answers = [Answer]()
                for try await answer in group { answers.append(answer) }
                return answers.sorted { $0.index < $1.index }
            }
            for answer in pair {
                output.append(contentsOf: answer.words)
                weights[answer.language, default: 0] += answer.weight
            }
        }
        guard output.count == slots.count else { throw Self.mismatch }
        if weights.max(by: { $0.value < $1.value })?.key == target {
            throw RXError.message("Текст уже на выбранном языке.")
        }
        return output
    }

    private static func translateBatch(_ lines: [String], index: Int, target: String,
                                       load: @escaping LyricsStore.Loader) async throws -> Answer {
        var payload = ""
        for (i, text) in lines.enumerated() {
            if i > 0 { payload += "\n" + marker(i) + "\n" }
            payload += text
        }
        guard let url = URL(string: "https://translate.googleapis.com/translate_a/single") else { throw failure }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("RXPlaya/1.0", forHTTPHeaderField: "User-Agent")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client", value: "dict-chrome-ex"), URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: target), URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: payload)
        ]
        guard let encoded = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") else {
            throw failure
        }
        request.httpBody = Data(encoded.utf8)
        let data = try await budget.run(request) { request in
            try await LyricBudget.shared.run(request, load: load)
        }
        try Task.checkCancellation()
        guard let root = try JSONSerialization.jsonObject(with: data) as? [Any], root.count > 2,
              let rows = root[0] as? [[Any]], let detected = root[2] as? String,
              !canonical(detected).isEmpty else { throw failure }
        var text = ""
        for row in rows {
            guard let segment = row.first as? String else { throw mismatch }
            text += segment
        }
        // Verify both count and order. A lost or duplicated delimiter must not
        // advance all later timestamps by a line.
        let parts = text.components(separatedBy: "\u{E000}")
        guard parts.count == lines.count else { throw mismatch }
        var words = [String]()
        for (i, part) in parts.enumerated() {
            let word: String
            if i == 0 { word = part.trimmed }
            else {
                let fragments = part.components(separatedBy: "\u{E001}")
                guard fragments.count == 2, Int(fragments[0].trimmed) == i else { throw mismatch }
                word = fragments[1].trimmed
            }
            guard !word.isEmpty, !word.contains("\u{E001}"),
                  word.split(whereSeparator: \.isNewline).count == lines[i].split(whereSeparator: \.isNewline).count
            else { throw mismatch }
            words.append(word)
        }
        return Answer(index: index, language: canonical(detected), weight: payload.utf16.count, words: words)
    }

    // Only translated strings are cached. Restore timestamps from the current source.
    private func remember(_ words: [String], key: String) {
        cache[key] = words
        recency.removeAll { $0 == key }
        recency.append(key)
        if recency.count > 12 { cache.removeValue(forKey: recency.removeFirst()) }
    }

    private func read(_ key: String) -> [String]? {
        guard let file = directory?.appendingPathComponent(key),
              let stored = try? Data(contentsOf: file), stored.count <= Self.maximumBytes else { return nil }
        #if canImport(Darwin)
        guard let expanded = try? (stored as NSData).decompressed(using: .zlib) else { return nil }
        let data = expanded as Data
        #else
        let data = stored
        #endif
        guard let words = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        return words
    }

    private func write(_ words: [String], key: String) {
        guard let directory else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = try JSONEncoder().encode(words)
            #if canImport(Darwin)
            let stored = try (json as NSData).compressed(using: .zlib) as Data
            #else
            let stored = json
            #endif
            guard stored.count <= Self.maximumBytes else { return }
            try stored.write(to: directory.appendingPathComponent(key),
                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            var entries = [(file: URL, modified: Date, size: Int)]()
            for file in files where file.lastPathComponent.count == 64 {
                let info = try file.resourceValues(forKeys: keys)
                entries.append((file, info.contentModificationDate ?? .distantPast, info.fileSize ?? 0))
            }
            var bytes = 0
            for entry in entries.sorted(by: { $0.modified > $1.modified }) {
                bytes += entry.size
                if bytes > Self.maximumBytes { try? fm.removeItem(at: entry.file) }
            }
        } catch {
            // A full or purged Caches directory must not prevent a successful translation.
        }
    }
}
