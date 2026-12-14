import Foundation

struct WavePreferences: Codable, Equatable, Sendable {
    enum MoodEnergy: String, Codable, CaseIterable, Sendable {
        case all, fun, active, calm, sad

        var title: String {
            switch self {
            case .all: "Любое"
            case .fun: "Весёлое"
            case .active: "Бодрое"
            case .calm: "Спокойное"
            case .sad: "Грустное"
            }
        }
    }

    enum Diversity: String, Codable, CaseIterable, Sendable {
        case `default`, favorite, popular, discover

        var title: String {
            switch self {
            case .default: "Разное"
            case .favorite: "Любимое"
            case .popular: "Популярное"
            case .discover: "Незнакомое"
            }
        }
    }

    enum Language: String, Codable, CaseIterable, Sendable {
        case any, russian, notRussian = "not-russian", instrumental

        var title: String {
            switch self {
            case .any: "Любой"
            case .russian: "Русский"
            case .notRussian: "Иностранный"
            case .instrumental: "Без слов"
            }
        }
    }

    var moodEnergy: MoodEnergy = .all
    var diversity: Diversity = .default
    var language: Language = .any
    var syncRatings = true

    private static let key = "wave.preferences.v1"

    static func stored(in defaults: UserDefaults = .standard) -> WavePreferences? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func load(from defaults: UserDefaults = .standard) -> WavePreferences {
        stored(in: defaults) ?? WavePreferences()
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    var stationSettings: [String: String] {
        // Instrumental filtering runs on device. Rotor has three language choices.
        ["moodEnergy": moodEnergy.rawValue, "diversity": diversity.rawValue,
         "language": language == .instrumental ? "any" : language.rawValue, "type": "rotor"]
    }
}

enum WaveFeedback: Sendable, Equatable {
    case started, finished, skipped, like, unlike, dislike, undislike

    var ratingPath: (collection: String, action: String)? {
        switch self {
        case .like: ("likes", "add-multiple")
        case .unlike: ("likes", "remove")
        case .dislike: ("dislikes", "add-multiple")
        case .undislike: ("dislikes", "remove")
        default: nil
        }
    }

    var playbackType: String? {
        switch self {
        case .started: "trackStarted"
        case .finished: "trackFinished"
        case .skipped: "skip"
        default: nil
        }
    }
}

/// A batch belongs to the page that supplied a track, including after a refill.
/// Retain only recent pages and the one song currently playing.
struct RotorSession: Sendable {
    struct Batch: Sendable {
        let id: String?
        let keys: Set<String>
    }

    let id = UUID()
    let station: String
    var cursor: String?
    var batches: [Batch] = []
    var current: (key: String, batch: Batch)?
    var started = false

    mutating func append(_ pages: [Batch], cursor: String?) {
        self.cursor = cursor
        batches.append(contentsOf: pages)
        if batches.count > 32 { batches.removeFirst(batches.count - 32) }
    }

    func batch(for key: String) -> Batch? {
        if let current, current.key == key { return current.batch }
        return batches.last { $0.keys.contains(key) }
    }
}
