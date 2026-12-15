import Foundation

/// Cross-catalogue selection is intentionally conservative. Do not silently play
/// a short excerpt, a cover by a different artist, or a different mix.
enum RecordingMatch {
    struct Identity {
        let query: String
        let title: String
        let artist: String
        let credit: String
        let seconds: Double
        let isrc: String

        init(_ track: Track) {
            var name = track.title.trimmed
            var by = track.artist.trimmed
            if track.source == .youtube || track.source == .soundcloud {
                for separator in [" - ", " — ", " – "] {
                    if let split = name.range(of: separator) {
                        let artistPart = String(name[..<split.lowerBound]).trimmed
                        let songPart = String(name[split.upperBound...]).trimmed
                        let suffix = songPart.folded
                        let version = ["remix", "live", "remaster", "instrumental", "acoustic", "edit", "version", "mix"]
                            .contains { suffix.hasSuffix($0) || suffix.hasPrefix($0) }
                        if !artistPart.isEmpty && !songPart.isEmpty && !version {
                            by = artistPart
                            name = songPart
                        }
                        break
                    }
                }
            }
            name = name.replacingOccurrences(
                of: #"(?i)\s*[\[(]\s*(?:(?:official\s+)?(?:(?:music|lyric|lyrics)\s+)?(?:video|audio|visualizer)|official\s+music\s+video|lyrics?|официальный\s+клип|премьера\s+клипа)(?:\s+(?:HD|4K))?\s*[\])]\s*$"#,
                with: "", options: .regularExpression)
            let clean = by.replacingOccurrences(of: #"(?i)\s*-\s*topic\s*$"#, with: "", options: .regularExpression)
            let main = clean.replacingOccurrences(of: #"(?i)(?:, | feat\.? | ft\.? | featuring | & ).+$"#,
                                                   with: "", options: .regularExpression)
            let song = name.replacingOccurrences(of: #"(?i)\s*[\[(](?:feat\.?|ft\.?|featuring)\s+[^)\]]+[\])]"#,
                                                  with: "", options: .regularExpression)
            query = main.trimmed + " " + song.trimmed
            title = song.folded
            artist = main.folded
            credit = clean.folded
            seconds = track.duration
            isrc = track.isrc?.trimmed.uppercased() ?? ""
        }

        func score(_ other: Self) -> Double? {
            guard !title.isEmpty, !artist.isEmpty, seconds > 0, other.seconds > 0,
                  abs(seconds - other.seconds) <= 3,
                  title == other.title, artist == other.artist else { return nil }
            let hasCodes = !isrc.isEmpty && !other.isrc.isEmpty
            if hasCodes && isrc != other.isrc { return nil }
            let codeBonus: Double = hasCodes ? 100 : 0
            let artistBonus: Double = credit == other.credit ? 5 : 0
            return codeBonus + artistBonus - abs(seconds - other.seconds)
        }
    }

    static func ranked(_ input: Track, among rows: [Track]) -> [Track] {
        let target = Identity(input)
        return rows.unique().enumerated().compactMap { pair -> (Double, Int, Track)? in
            guard let score = target.score(Identity(pair.element)) else { return nil }
            return (score, pair.offset, pair.element)
        }.sorted { a, b in a.0 == b.0 ? a.1 < b.1 : a.0 > b.0 }.map { $0.2 }
    }
}
