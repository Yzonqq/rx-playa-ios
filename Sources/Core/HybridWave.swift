import Foundation

/// Ranking for the fallback stations only. Never infer the absence of vocals
/// from missing lyrics, and never replace the server's mood with a local guess.
struct HybridWave: Sendable {
    let preferences: WavePreferences
    let known: Set<String>
    let favorites: Set<String>
    let popular: Set<String>

    init(_ preferences: WavePreferences, library: Library, chart: [Track]) {
        self.preferences = preferences
        favorites = Set(library.favorites.flatMap(\.signatures))
        known = favorites.union(library.recent.flatMap(\.signatures))
        popular = Set(chart.flatMap(\.signatures))
    }

    static func instrumental(_ track: Track) -> Bool {
        if let flag = track.instrumental { return flag }
        let title = track.title.lowercased()
        return track.languageCode?.lowercased() == "zxx" ||
            ["instrumental", "инструментал", "без слов", "минусовка", "no vocals"].contains { title.contains($0) }
    }

    private func acceptsLanguage(_ track: Track) -> Bool {
        switch preferences.language {
        case .any: return true
        case .instrumental: return Self.instrumental(track)
        case .russian, .notRussian:
            guard !Self.instrumental(track) else { return false }
            let language = track.languageCode?.lowercased().split(separator: "-").first.map(String.init)
            let russian: Bool
            if let language, language != "und", !language.isEmpty {
                russian = language == "ru" || language == "rus"
            } else {
                let letters = track.title.lowercased()
                guard letters.contains(where: \.isLetter) else { return false }
                russian = letters.range(of: "[а-яё]", options: .regularExpression) != nil
            }
            return russian == (preferences.language == .russian)
        }
    }

    private func affinity(_ item: Track) -> Int {
        let terms: [String]
        let range: ClosedRange<Double>
        switch preferences.moodEnergy {
        case .all: return 0
        case .active: terms = ["workout", "dance", "house", "энерг", "бодр"]; range = 120...240
        case .fun: terms = ["party", "happy", "funk", "весёл", "весел"]; range = 100...140
        case .calm: terms = ["ambient", "piano", "relax", "chill", "спокой"]; range = 45...100
        case .sad: terms = ["sad", "melanchol", "груст", "печаль"]; range = 40...90
        }
        let text = (item.title + " " + item.album).lowercased()
        let tag = terms.contains { text.contains($0) }
        return (tag ? 4 : 0) + (item.bpm.map(range.contains) == true ? 2 : 0)
    }

    func rank(_ rows: [Track]) -> [Track] {
        let sorted = rows.unique().enumerated().compactMap { pair -> (Int, Int, Track)? in
            let item = pair.element
            guard acceptsLanguage(item) else { return nil }
            let keys = item.signatures
            var score = affinity(item)
            switch preferences.diversity {
            case .default: break
            case .discover:
                guard known.isDisjoint(with: keys) else { return nil }
            case .favorite:
                if !favorites.isDisjoint(with: keys) { score += 12 }
            case .popular:
                if !popular.isDisjoint(with: keys) { score += 12 }
            }
            return (score, pair.offset, item)
        }
        return sorted.sorted { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 > rhs.0
        }.map { $0.2 }
    }
}
