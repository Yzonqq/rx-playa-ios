import SwiftUI

struct GroupsView: View {
    @EnvironmentObject private var player: Player
    @Environment(\.dynamicTypeSize) private var type
    let byArtist: Bool
    @State private var query = ""
    @AppStorage("library.grid") private var grid = true
    @AppStorage("library.groupSort") private var sort = 0

    struct Grouping: Identifiable {
        let id: String
        let title: String
        let tracks: [Track]
    }

    private var groups: [Grouping] {
        let source = (player.library.files + player.library.favorites + player.library.lists.flatMap(\.items)).unique()
        let key = query.trimmed
        let visible = source.filter { track in
            let field = byArtist ? track.artist : track.album
            return !field.trimmed.isEmpty &&
                (key.isEmpty || (field + " " + track.artist).localizedCaseInsensitiveContains(key))
        }
        let grouped = Dictionary(grouping: visible) { track in
            byArtist ? track.artist.lowercased() : track.album.lowercased() + "|" + track.artist.lowercased()
        }
        return grouped.compactMap { key, rows -> Grouping? in
            guard let first = rows.first else { return nil }
            return Grouping(id: key, title: byArtist ? first.artist : first.album, tracks: rows)
        }.sorted { a, b in
            if sort == 2 && a.tracks.count != b.tracks.count { return a.tracks.count > b.tracks.count }
            let order = a.title.localizedStandardCompare(b.title)
            if order == .orderedSame { return a.id < b.id }
            return order == (sort == 1 ? .orderedDescending : .orderedAscending)
        }
    }

    var body: some View {
        let items = groups
        ScrollView {
            if items.isEmpty {
                EmptyBlock(title: query.isEmpty ? "Пока пусто" : "Нет совпадений",
                           description: query.isEmpty ? "Добавьте треки с заполненными метаданными в медиатеку." :
                            "Попробуйте другое название или имя исполнителя.",
                           icon: byArtist ? "music.mic" : "opticaldisc")
            } else if grid && !type.isAccessibilitySize {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 142, maximum: 224), spacing: 8)],
                          alignment: .leading, spacing: 8) {
                    ForEach(items) { group in
                        NavigationLink {
                            TrackPage(title: group.title, collection: .shelf(group.tracks))
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                GeometryReader { geo in
                                    let size = max(1, geo.size.width)
                                    Art(track: group.tracks.first, size: size, radius: byArtist ? size / 2 : 14)
                                }
                                .aspectRatio(1, contentMode: .fit)
                                metadata(group)
                                    .padding(.horizontal, 4)
                            }
                            .padding(.bottom, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { groupActions(group) }
                    }
                }.pagePadding()
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(items) { group in
                        HStack(spacing: 8) {
                            NavigationLink {
                                TrackPage(title: group.title, collection: .shelf(group.tracks))
                            } label: {
                                HStack(spacing: 8) {
                                    Art(track: group.tracks.first, size: 56, radius: byArtist ? 28 : 10)
                                    metadata(group)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu { groupActions(group) }
                            IconAction(title: "Слушать \(group.title)", icon: "play.fill", size: 17) {
                                player.play(group.tracks)
                            }.background(Color.rxPanel, in: Circle())
                        }
                    }
                }.pagePadding()
            }
        }
        .navigationTitle(byArtist ? "Исполнители" : "Альбомы")
        .searchable(text: $query, prompt: byArtist ? "Имя исполнителя" : "Альбом или исполнитель")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if !type.isAccessibilitySize {
                        Picker("Вид", selection: $grid) {
                            Label("Сетка", systemImage: "square.grid.2x2").tag(true)
                            Label("Список", systemImage: "list.bullet").tag(false)
                        }
                    }
                    Picker("Сортировка", selection: $sort) {
                        Text("От А до Я").tag(0)
                        Text("От Я до А").tag(1)
                        Text("Сначала больше треков").tag(2)
                    }
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .accessibilityLabel("Вид и сортировка")
            }
        }
    }

    private func metadata(_ group: Grouping) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(group.title).font(.subheadline.bold())
            if !byArtist { Text(group.tracks.first?.artist ?? "").font(.subheadline).foregroundStyle(.secondary) }
            Text(trackCountLabel(group.tracks.count)).font(.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func groupActions(_ group: Grouping) -> some View {
        Button { player.play(group.tracks) } label: { Label("Слушать", systemImage: "play.fill") }
        Button { player.play(group.tracks.shuffled()) } label: { Label("Перемешать", systemImage: "shuffle") }
    }
}

