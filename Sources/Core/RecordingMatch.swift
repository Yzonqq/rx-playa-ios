import Foundation

/// A provider may add an intro or outro, especially in a video. A different
/// recording, mix or primary artist still disqualifies a candidate.
enum RecordingMatch {
    static let toleranceSeconds: Double = 15

    struct Identity {
        let query: String
        let title: String
        let artist: String
        let credit: String
        let seconds: Double
        let isrc: String

        private static let separator = #"\s*[\u2013\u2014]\s*|\s+[-\u2010\u2011\u2212]\s+"#
        private static let version = #"\b(?:remix|mix|live|remaster(?:ed)?|instrumental|acoustic|edit|version|cover|karaoke|slowed|sped\s*up|nightcore|ремикс|микс|лайв|кавер|версия|инструментал|акустика)\b"#

        init(_ track: Track) {
            var name = Self.stripVideoLabels(Self.spaces(track.title))
            var artists = Self.credits(track.artist)
            // On video and uploader platforms the channel is often a label.
            // A suffix such as "Song - Club Remix" belongs to the title.
            if let split = name.range(of: Self.separator, options: .regularExpression) {
                let prefix = Self.credits(String(name[..<split.lowerBound]))
                let song = String(name[split.upperBound...]).trimmed
                let media = track.source == .youtube || track.source == .soundcloud
                let repeatsArtist = prefix.first?.folded == artists.first?.folded
                if !prefix.isEmpty, !song.isEmpty, repeatsArtist || (media && !Self.versionSuffix(song)) {
                    artists = prefix
                    name = song
                }
            }

            name = Self.removeGuests(name)
            let main = artists.first ?? ""
            query = [main, name].filter { !$0.isEmpty }.joined(separator: " ")
            title = name.folded
            artist = main.folded
            credit = artists.map(\.folded).joined(separator: "|")
            seconds = track.duration
            isrc = (track.isrc ?? "").uppercased().filter { !$0.isWhitespace && $0 != "-" }
        }

        private static func spaces(_ raw: String) -> String {
            raw.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// Split credits on explicit separators only. A band called "Duran Duran"
        /// keeps its name, while duplicate entries from a provider collapse.
        private static func credits(_ raw: String) -> [String] {
            let artist = spaces(raw)
                .replacingOccurrences(of: #"(?i)\s*[-–—]\s*topic\s*$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)[(\[]?\s*\b(?:feat(?:uring)?|ft)(?=\.|\s|$)\.?"#,
                                      with: ",", options: .regularExpression)
            let split = CharacterSet(charactersIn: ",;&")
            let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "()[]"))
            var seen = Set<String>()
            return artist.components(separatedBy: split).compactMap { part in
                let clean = part.trimmingCharacters(in: edges)
                let key = clean.folded
                return !key.isEmpty && seen.insert(key).inserted ? clean : nil
            }
        }

        private static func stripVideoLabels(_ raw: String) -> String {
            let label = #"(?:(?:official\s+)?(?:(?:music|lyric|lyrics)\s+)?(?:video|audio|visualizer)|lyrics?|официальный\s+клип|премьера\s+клипа)"#
            let quality = #"(?:HD|4K|1080p|720p)"#
            let wrapped = #"(?i)[(\[]\s*(?:"# + label + #"(?:\s+"# + quality + #")?|"# + quality + #")\s*[)\]]"#
            let bare = #"(?i)\s+(?:[|–—-]\s*)?(?:official\s+(?:(?:music|lyrics?)\s+)?(?:video|audio|visualizer)|официальный\s+клип)(?:\s+"# + quality + #")?\s*$"#
            let clean = raw.replacingOccurrences(of: wrapped, with: " ", options: .regularExpression)
                .replacingOccurrences(of: bare, with: "", options: .regularExpression)
            return spaces(clean)
        }

        private static func versionSuffix(_ text: String) -> Bool {
            if text.range(of: separator, options: .regularExpression) != nil { return false }
            let pattern = "(?i)^(?:" + version + ")(?:\\s|$)|" + version + #"(?:\s+\d{4})?$"#
            return text.range(of: pattern, options: .regularExpression) != nil
        }

        private static func removeGuests(_ raw: String) -> String {
            // Remove explicit guest credits, retaining any following mix label.
            // Ambiguous credits containing a version name stay intact.
            let marker = #"(?:feat(?:uring)?|ft)(?=\.|\s|$)\.?"#
            let bracketed = #"(?i)[(\[]\s*"# + marker + #"[^)\]]*[)\]]"#
            var song = raw
            while let group = song.range(of: bracketed, options: .regularExpression) {
                guard song[group].range(of: version, options: [.regularExpression, .caseInsensitive]) == nil else { break }
                song.replaceSubrange(group, with: " ")
            }
            if let feature = song.range(of: #"(?i)\s+"# + marker, options: .regularExpression) {
                let tail = String(song[feature.upperBound...])
                let label = tail.range(of: #"[(\[]|"# + separator, options: .regularExpression)?.lowerBound ?? tail.endIndex
                if tail[..<label].range(of: version, options: [.regularExpression, .caseInsensitive]) == nil {
                    let prefix = String(song[..<feature.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,;&-–—"))
                    song = prefix + " " + tail[label...]
                }
            }
            return spaces(song)
        }

        func matchesMetadata(_ other: Self) -> Bool {
            !title.isEmpty && !artist.isEmpty && title == other.title && artist == other.artist &&
                (isrc.isEmpty || other.isrc.isEmpty || isrc == other.isrc)
        }

        func score(_ other: Self) -> Double? {
            let difference = abs(seconds - other.seconds)
            guard seconds > 0, other.seconds > 0, difference <= RecordingMatch.toleranceSeconds,
                  matchesMetadata(other) else { return nil }
            let codeBonus: Double = !isrc.isEmpty && !other.isrc.isEmpty ? 100 : 0
            let artistBonus: Double = credit == other.credit ? 5 : 0
            return codeBonus + artistBonus - difference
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
