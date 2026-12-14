import Foundation

struct WaveResults: Sendable {
    let tracks: [Track]
    let fromRotor: Bool
    var notice: String?
}

extension Catalog {
    func recommendations(seed: Track?, personal: Bool, preferences: WavePreferences,
                         useYandex: Bool, pool: [Track], library: Library,
                         chart: [Track], reset: Bool) async -> WaveResults {
        var notice: String?
        if useYandex && (personal || seed?.source == .yandex) {
            do {
                let station = personal ? nil : seed
                if reset { await yandex.resetWave() }
                try Task.checkCancellation()
                let songs = try await yandex.wave(station)
                let tracks = preferences.language == .instrumental ? songs.filter(HybridWave.instrumental) : songs
                if !tracks.isEmpty {
                    return WaveResults(tracks: tracks, fromRotor: true)
                }
                notice = "Станция Яндекса не вернула подходящие записи. Используется подбор RX Wave."
            } catch {
                notice = "Станция Яндекса недоступна. " + error.localizedDescription
            }
        }
        guard !Task.isCancelled else { return WaveResults(tracks: [], fromRotor: false) }
        let hybrid = HybridWave(preferences, library: library, chart: chart)
        var librarySeeds = [Track]()
        if seed == nil && pool.isEmpty {
            if Keychain.read("soundcloud") != nil {
                librarySeeds += (try? await soundcloud.stationSeeds()) ?? []
            }
            if hasSoundCloud && AccountIntegration.profile(.spotify) != nil {
                librarySeeds += (try? await AccountIntegration.shared.spotifySeeds()) ?? []
            }
        }
        let example = seed ?? (pool + librarySeeds).first { $0.source != .local }
        var remote = [Track]()
        if let example, example.source != .local {
            let sound = hasSoundCloud
            let spotify = AccountIntegration.profile(.spotify) != nil
            remote = await withTaskGroup(of: (Int, [Track]).self) { tasks in
                if sound {
                    tasks.addTask {
                        if example.source == .soundcloud,
                           let related = try? await soundcloud.related(example), !related.isEmpty {
                            return (0, related)
                        }
                        let songs = (try? await soundcloud.search(example.artist + " " + example.title)) ?? []
                        if let match = RecordingMatch.ranked(example, among: songs).first,
                           let related = try? await soundcloud.related(match), !related.isEmpty {
                            return (0, related + songs)
                        }
                        return (0, songs)
                    }
                }
                if spotify && (sound || useYandex) {
                    tasks.addTask { (1, await relatedSpotify(example)) }
                }
                if example.source == .vk && Keychain.read("vk") != nil {
                    tasks.addTask { (2, (try? await vk.search(example.artist)) ?? []) }
                }
                var bySource = [[Track]](repeating: [], count: 3)
                for await (index, tracks) in tasks { bySource[index] = tracks }
                var result = [Track]()
                for index in 0..<(bySource.map(\.count).max() ?? 0) {
                    for source in bySource where source.indices.contains(index) { result.append(source[index]) }
                }
                return result
            }
        }
        return WaveResults(tracks: hybrid.rank(remote + librarySeeds + pool.shuffled()), fromRotor: false, notice: notice)
    }
}
