import SwiftUI
import Combine

/// Library.record counts starts. There are no timestamps or finished-play
/// events, so the charts aggregate only those counts, never estimated minutes.
struct ReplayStats: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: String
        let title: String
        let subtitle: String
        let count: Int
        let tracks: [Track]
    }

    let total: Int
    let distinct: Int
    let songs: [Entry]
    let artists: [Entry]
    let albums: [Entry]
    var queue: [Track] { songs.compactMap { $0.tracks.first } }
    var unavailable: Int { distinct - songs.count }

    private struct Key: Hashable {
        let artist: String
        let album: String
        init(_ track: Track, byAlbum: Bool) {
            func identity(_ value: String) -> String {
                value.trimmed.folding(options: [.caseInsensitive, .widthInsensitive],
                                      locale: Locale(identifier: "ru_RU"))
            }
            artist = identity(track.artist)
            album = byAlbum ? identity(track.album) : ""
        }
    }

    init(_ library: Library) {
        let starts = library.plays.filter { $0.value > 0 }
        total = starts.values.reduce(0, +)
        distinct = starts.count
        // The metadata ring is capped at 500. Saved songs can still be ranked
        // after leaving it. Keep each source ID once, preferring the local copy.
        let recent = Dictionary(library.recent.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        let tracks = library.all.filter { starts[$0.id] != nil }.sorted { lhs, rhs in
            let a = starts[lhs.id, default: 0]
            let b = starts[rhs.id, default: 0]
            if a != b { return a > b }
            let left = recent[lhs.id, default: Int.max]
            let right = recent[rhs.id, default: Int.max]
            return left == right ? lhs.id < rhs.id : left < right
        }
        songs = tracks.map { song in
            Entry(id: song.id, title: song.title, subtitle: song.artist,
                  count: starts[song.id, default: 0], tracks: [song])
        }

        func groups(byAlbum: Bool) -> [Entry] {
            let eligible = tracks.filter { row in
                byAlbum ? !row.album.trimmed.isEmpty :
                    (!row.artist.trimmed.isEmpty && row.artist != "Неизвестный исполнитель")
            }
            let collections = Dictionary(grouping: eligible) { Key($0, byAlbum: byAlbum) }
            let items = collections.values.compactMap { group -> Entry? in
                guard let first = group.first else { return nil }
                let count = group.reduce(0) { $0 + starts[$1.id, default: 0] }
                let subtitle = byAlbum ? first.artist : "Треков · \(group.count)"
                return Entry(id: first.id, title: byAlbum ? first.album : first.artist,
                             subtitle: subtitle, count: count, tracks: group)
            }
            return items.sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                let comparison = a.title.localizedStandardCompare(b.title)
                return comparison == .orderedSame ? a.id < b.id : comparison == .orderedAscending
            }
        }
        artists = groups(byAlbum: false)
        albums = groups(byAlbum: true)
    }

    var shareText: String {
        var lines = ["RX Playa · Replay", "Запусков · \(total)", "Разных треков · \(distinct)"]
        if let artist = artists.first { lines.append("Исполнитель · \(artist.title)") }
        if let album = albums.first { lines.append("Альбом · \(album.title) — \(album.subtitle)") }
        for (index, song) in songs.prefix(5).enumerated() {
            lines.append("\(index + 1). \(song.title) — \(song.subtitle) · \(song.count)")
        }
        return lines.joined(separator: "\n")
    }
}

private enum ReplaySection: String, CaseIterable, Identifiable {
    case songs = "Треки", artists = "Исполнители", albums = "Альбомы"
    var id: String { rawValue }
    func rows(in data: ReplayStats) -> [ReplayStats.Entry] {
        switch self {
        case .songs: data.songs
        case .artists: data.artists
        case .albums: data.albums
        }
    }
}

struct ReplayView: View {
    @EnvironmentObject private var player: Player
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @AppStorage("intensity") private var intensity = 0.75
    @AppStorage("saveHistory") private var logging = true
    @State private var summary: ReplayStats?
    @State private var revision = 0

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if let data = summary {
                        if data.total > 0 {
                            header(data)
                            metrics(data, reader: reader)
                            if !data.songs.isEmpty { actions(data) }
                            ForEach(ReplaySection.allCases) { section in
                                let rows = section.rows(in: data)
                                if !rows.isEmpty {
                                    ReplayChart(section: section, rows: rows, limit: 5)
                                        .id(section)
                                }
                            }
                            if data.unavailable > 0 {
                                Text("Треков без метаданных · \(data.unavailable). Их запуски входят в общий итог. В рейтингах показаны записи, которые сохранились в медиатеке и истории.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            NavigationLink { TrackPage(title: "История", collection: .recent) } label: {
                                Label("История прослушиваний", systemImage: "clock")
                                    .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                            }
                        } else {
                            EmptyBlock(title: "Пока нет статистики",
                                       description: "Включите музыку с сохранением истории, и здесь появятся ваши самые частые треки, исполнители и альбомы.",
                                       icon: "chart.bar.fill")
                        }
                        if !logging {
                            Toggle("Сохранять историю прослушиваний", isOn: $logging)
                                .padding(14).glass(18)
                        }
                    } else {
                        ProgressView("Собираем Replay…")
                            .frame(maxWidth: .infinity).padding(.vertical, 60)
                    }
                }
                .pagePadding()
            }
        }
        .background(Color.rxGround)
        .navigationTitle("Replay").navigationBarTitleDisplayMode(.inline)
        .onReceive(player.$library.dropFirst()) { _ in revision &+= 1 }
        .task(id: revision) {
            let snapshot = player.library
            let results = await Task.detached(priority: .userInitiated) { ReplayStats(snapshot) }.value
            if !Task.isCancelled { summary = results }
        }
    }

    private func header(_ data: ReplayStats) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Часто слушаю", systemImage: "waveform")
                .font(.subheadline.bold()).foregroundStyle(.white.opacity(0.86))
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(data.total.formatted())
                        .font(.system(size: 50, weight: .heavy, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.4)
                    Text("запусков треков").font(.subheadline.weight(.medium))
                }
                Spacer(minLength: 0)
                if let song = data.songs.first?.tracks.first {
                    Button { player.play(data.queue) } label: {
                        Art(track: song, size: 78, radius: 13)
                            .overlay { Image(systemName: "play.fill").padding(10).background(.black.opacity(0.52), in: Circle()) }
                    }.buttonStyle(.plain)
                    .accessibilityLabel("Включить \(song.title)")
                }
            }
            Text("За всю сохранённую историю на этом iPhone. Считаем каждый запуск, даже если вы переключили трек.")
                .font(.footnote).foregroundStyle(.white.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading).padding(18)
        .background {
            ZStack {
                LinearGradient(colors: [Color(rgb: 0x631c48), Color(rgb: 0x251f47)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if !reduceTransparency, mode != .off, mode != .lite, intensity > 0,
                   !ProcessInfo.processInfo.isLowPowerModeEnabled,
                   let cover = data.songs.first?.tracks.first {
                    Art(track: cover, size: 130, radius: 0)
                        .blur(radius: 18).scaleEffect(3.6).opacity(0.48 * intensity)
                }
                LinearGradient(colors: [.black.opacity(0.45), .black.opacity(0.18)],
                               startPoint: .bottomLeading, endPoint: .topTrailing)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func metrics(_ data: ReplayStats, reader: ScrollViewProxy) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
            ForEach(ReplaySection.allCases) { section in
                let rows = section.rows(in: data)
                Button {
                    withAnimation(reduced ? nil : .snappy) { reader.scrollTo(section, anchor: .top) }
                } label: {
                    VStack(spacing: 3) {
                        Text((section == .songs ? data.distinct : rows.count).formatted())
                            .font(.title2.bold()).monospacedDigit()
                        Text(section.rawValue).font(.caption).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 70)
                    .background(Color.rxPanel, in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain).disabled(rows.isEmpty)
            }
        }
    }

    private func actions(_ data: ReplayStats) -> some View {
        HStack(spacing: 10) {
            Button { player.play(data.queue) } label: {
                Label("Слушать Replay", systemImage: "play.fill")
                    .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(Color.rxGround).background(Color.rxInk, in: Capsule())
            }.buttonStyle(.plain)
            ShareLink(item: data.shareText) {
                Image(systemName: "square.and.arrow.up").frame(width: 46, height: 46).glass(23)
            }.accessibilityLabel("Поделиться статистикой")
        }
    }
}

private struct ReplayChart: View {
    @EnvironmentObject private var player: Player
    let section: ReplaySection
    let rows: [ReplayStats.Entry]
    let limit: Int?

    var body: some View {
        let visible = limit.map { Array(rows.prefix($0)) } ?? rows
        LazyVStack(spacing: 6) {
            if let limit {
                HStack {
                    Text(section.rawValue).font(.title2.bold())
                    Spacer()
                    if rows.count > limit {
                        NavigationLink("Все") {
                            ScrollView {
                                ReplayChart(section: section, rows: rows, limit: nil).pagePadding()
                            }.navigationTitle(section.rawValue)
                        }.font(.subheadline.bold())
                    }
                }.frame(minHeight: 44)
            }
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                if section == .songs {
                    Button { player.play(rows.compactMap { $0.tracks.first }, from: index) } label: {
                        row(item, rank: index + 1)
                    }.buttonStyle(.plain)
                    .contextMenu { if let song = item.tracks.first { TrackActions(track: song) } }
                } else {
                    NavigationLink { TrackPage(title: item.title, collection: .shelf(item.tracks)) } label: {
                        row(item, rank: index + 1)
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func row(_ item: ReplayStats.Entry, rank: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(rank)").font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(rank <= 3 ? Color.rxHeart : Color.secondary)
                .frame(minWidth: 18)
            Art(track: item.tracks.first, size: 46, radius: section == .artists ? 23 : 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.subheadline.weight(.semibold))
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(item.count.formatted()).font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(.secondary).accessibilityLabel("Запусков · \(item.count)")
        }
        .multilineTextAlignment(.leading)
        .frame(minHeight: 56).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
