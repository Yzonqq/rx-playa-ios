import SwiftUI
import UIKit

private enum SearchScope: String, CaseIterable, Identifiable {
    case all = "Все площадки"
    case library = "Медиатека"
    case yandex = "Яндекс"
    case vk = "ВК"
    case soundcloud = "SoundCloud"
    case spotify = "Spotify"
    case youtube = "YouTube"
    case files = "На iPhone"

    var id: String { rawValue }

    var source: Source? {
        switch self {
        case .all, .library: nil
        case .yandex: .yandex
        case .vk: .vk
        case .soundcloud: .soundcloud
        case .spotify: .spotify
        case .youtube: .youtube
        case .files: .local
        }
    }

    var searchesWeb: Bool { self != .library && self != .files }
    var showsLists: Bool { self == .all || self == .library }
}

private enum SearchKind: String, CaseIterable, Identifiable {
    case all = "Всё"
    case songs = "Треки"
    case artists = "Исполнители"
    case albums = "Альбомы"
    case playlists = "Плейлисты"
    var id: String { rawValue }
}

private struct SearchRequest: Hashable {
    let query: String
    let scope: SearchScope
    let retry: Int
}

private struct SearchFolder: Identifiable {
    let id: String
    let title: String
    let detail: String
    let tracks: [Track]
}

private struct SearchArtwork: View {
    let entity: SearchEntity
    let artist: Bool
    @Environment(\.displayScale) private var scale
    @State private var image: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        let video = entity.source == .youtube
        let symbol = video ? "play.rectangle.on.rectangle" : (artist ? "person.fill" : "opticaldisc")
        let width: CGFloat = video ? 72 : 46
        ZStack {
            Color.rxPanel
            if let image, entity.artwork == loadedURL {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: symbol).font(.headline).foregroundStyle(.secondary)
            }
        }
        .frame(width: width, height: video ? 41 : 46)
        .clipShape(RoundedRectangle(cornerRadius: artist ? 23 : 8, style: .continuous))
        .accessibilityHidden(true)
        .task(id: entity.artwork) {
            guard let url = entity.artwork else { return }
            let cover = await CoverStore.shared.load(url, pixels: CoverStore.bucket(width * scale))
            guard !Task.isCancelled else { return }
            image = cover
            loadedURL = url
        }
    }
}

struct SearchView: View {
    @Binding var query: String
    @EnvironmentObject private var player: Player
    @State private var scope = SearchScope.all
    @State private var kind = SearchKind.all
    @State private var busy = false
    @State private var page = SearchPage()
    @State private var libraryHits = [Track]()
    @State private var showAllHistory = false
    @State private var retry = 0
    @State private var moreOperation: Task<Void, Never>?

    private var request: SearchRequest {
        SearchRequest(query: query.trimmed, scope: scope, retry: retry)
    }

    private var currentCategory: SearchCategory? {
        switch kind {
        case .albums: .album
        case .artists: .artist
        case .playlists: nil
        case .songs, .all: .track
        }
    }

    private var canLoadMore: Bool {
        guard let currentCategory else { return false }
        return page.hasMore(for: currentCategory)
    }

    var body: some View {
        let pending = request
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                scopeBar
                if pending.query.isEmpty {
                    if !player.library.queries.isEmpty { recent }
                    ExploreView { term in
                        kind = .all
                        query = term
                    }
                } else {
                    kindBar
                    if busy {
                        HStack(spacing: 9) {
                            ProgressView().controlSize(.small)
                            Text("Поиск по каталогам…").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if !page.messages.isEmpty { notices }
                    if !libraryHits.isEmpty && scope.searchesWeb { libraryLink }
                    results
                    if canLoadMore && !busy {
                        if moreOperation != nil {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                        } else {
                            Button("Загрузить ещё") { loadMore(pending) }
                                .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44).glass(16)
                        }
                    }
                }
            }.pagePadding()
        }
        .background(Color.rxGround)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Поиск")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { AccountsView() } label: {
                    Image(systemName: "person.crop.circle.badge.plus")
                        .frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("Подключить источник")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Трек, исполнитель или альбом")
        .onSubmit(of: .search) { remember(query) }
        .onChange(of: pending.query.isEmpty) { _, empty in
            if empty { kind = .all; showAllHistory = false }
        }
        .task(id: pending) { await search(pending) }
        .onDisappear { moreOperation?.cancel() }
    }

    private var scopeBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(SearchScope.allCases) { provider in
                    Button {
                        scope = provider
                        if !scope.showsLists && kind == .playlists { kind = .all }
                    } label: {
                        Text(provider.rawValue).font(.subheadline.weight(.semibold))
                            .foregroundStyle(scope == provider ? Color.rxGround : Color.rxInk)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(scope == provider ? Color.rxInk : Color.rxPanel, in: Capsule())
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(scope == provider ? .isSelected : [])
                }
            }
        }.scrollIndicators(.hidden)
    }

    private var kindBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 16) {
                ForEach(SearchKind.allCases.filter {
                    $0 != .playlists || scope.showsLists
                }) { item in
                    Button { kind = item } label: {
                        Text(item == .albums && scope == .youtube ? "Подборки" : item.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(kind == item ? Color.rxInk : Color.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .overlay(alignment: .bottom) {
                                if kind == item { Capsule().fill(Color.accentColor).frame(height: 3) }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(kind == item ? .isSelected : [])
                }
            }
        }.scrollIndicators(.hidden)
    }

    private var recent: some View {
        let history = player.library.queries
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Недавние").font(.title3.bold())
                Spacer()
                Button("Очистить") {
                    player.library.queries = []
                    showAllHistory = false
                }.font(.subheadline).frame(minHeight: 44)
            }
            ForEach(Array(history.prefix(showAllHistory ? history.count : 3)), id: \.self) { term in
                HStack(spacing: 2) {
                    Button {
                        query = term
                        remember(term)
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: "clock").foregroundStyle(.secondary)
                            Text(term).font(.body).multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button {
                        player.library.queries.removeAll { $0 == term }
                    } label: {
                        Image(systemName: "xmark").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("Убрать из истории «\(term)»")
                }
            }
            if history.count > 3 {
                Button(showAllHistory ? "Свернуть" : "Все запросы · \(history.count)") {
                    showAllHistory.toggle()
                }.font(.subheadline).frame(minHeight: 44)
            }
        }
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(page.messages, id: \.self) { text in
                Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                Button("Повторить") { retry += 1 }.frame(minHeight: 44)
                NavigationLink { AccountsView() } label: { Text("Источники").frame(minHeight: 44) }
            }.font(.subheadline.weight(.semibold))
        }.padding(.horizontal, 12).padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading).glass(16)
    }

    private var libraryLink: some View {
        NavigationLink {
            TrackPage(title: "В медиатеке", collection: .shelf(libraryHits))
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "music.note.house.fill").foregroundStyle(Color.accentColor)
                Text("В медиатеке").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(libraryHits.count)").monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 13).frame(minHeight: 48).glass(16)
        }.buttonStyle(.plain).simultaneousGesture(TapGesture().onEnded { remember(query) })
    }

    @ViewBuilder private var results: some View {
        let tracks = page.items
        let playlists = matchingLists
        if kind == .artists || kind == .albums {
            let folders = groupedTracks(by: kind)
            let remote = kind == .artists ? page.artists : page.albums
            let videoLists = kind == .albums ? page.videoLists : []
            ForEach(remote) { entity in entityRow(entity, artist: kind == .artists) }
            if !videoLists.isEmpty {
                Text("Подборки YouTube").font(.title3.bold())
                ForEach(videoLists) { entity in playlistLink(entity) }
            }
            if folders.isEmpty && remote.isEmpty && videoLists.isEmpty && !busy && !canLoadMore { noMatches }
            else {
                ForEach(folders) { item in
                    NavigationLink { TrackPage(title: item.title, collection: .shelf(item.tracks)) } label: {
                        collectionRow(item.title, detail: item.detail, cover: item.tracks.first, round: kind == .artists)
                    }.buttonStyle(.plain).simultaneousGesture(TapGesture().onEnded { remember(query) })
                }
            }
        } else {
            if kind == .all || kind == .playlists {
                if !playlists.isEmpty {
                    Text("Плейлисты").font(.title3.bold())
                    ForEach(playlists) { list in
                        NavigationLink { TrackPage(title: list.title, collection: .playlist(list.id)) } label: {
                            collectionRow(list.title, detail: "В медиатеке · \(list.items.count)",
                                          cover: list.items.first, round: false)
                        }.buttonStyle(.plain).simultaneousGesture(TapGesture().onEnded { remember(query) })
                    }
                }
            }
            if kind == .all {
                if let first = tracks.first {
                    Text("Лучшее совпадение").font(.title3.bold())
                    searchRow(first).padding(.leading, 10).padding(.vertical, 9).glass(19)
                }
                preview(.artists, rows: page.artists)
                preview(.albums, rows: page.albums)
                if !page.videoLists.isEmpty {
                    previewHeader("Подборки YouTube", category: .albums)
                    ForEach(page.videoLists.prefix(2)) { entity in playlistLink(entity) }
                }
            }
            if kind != .playlists && !tracks.isEmpty {
                let remainder = kind == .all ? Array(tracks.dropFirst()) : tracks
                if !remainder.isEmpty {
                    Text("Треки").font(.title3.bold())
                    ForEach(remainder) { track in searchRow(track) }
                }
            }
            if !busy && (kind == .playlists || tracks.isEmpty) && (kind == .songs || playlists.isEmpty)
                && (kind != .all || (page.artists.isEmpty && page.albums.isEmpty && page.videoLists.isEmpty)) {
                noMatches
            }
        }
    }

    private func previewHeader(_ name: String, category: SearchKind) -> some View {
        Button { kind = category } label: {
            HStack(spacing: 8) {
                Text(name).font(.title3.bold())
                Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func preview(_ category: SearchKind, rows: [SearchEntity]) -> some View {
        let artist = category == .artists
        if !rows.isEmpty {
            previewHeader(category.rawValue, category: category)
            ForEach(rows.prefix(2)) { entity in entityRow(entity, artist: artist) }
        } else {
            let folders = groupedTracks(by: category)
            if !folders.isEmpty {
                previewHeader(category.rawValue, category: category)
                ForEach(folders.prefix(2)) { item in
                    NavigationLink { TrackPage(title: item.title, collection: .shelf(item.tracks)) } label: {
                        collectionRow(item.title, detail: item.detail, cover: item.tracks.first, round: artist)
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func playlistLink(_ entity: SearchEntity) -> some View {
        Link(destination: entity.link) {
            HStack(spacing: 11) {
                SearchArtwork(entity: entity, artist: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entity.name).font(.subheadline.bold())
                    Text(entity.subtitle.isEmpty ? "YouTube" : entity.subtitle)
                        .font(.caption).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right.square").frame(width: 44, height: 44)
            }.multilineTextAlignment(.leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func entityRow(_ entity: SearchEntity, artist: Bool) -> some View {
        HStack(spacing: 0) {
            Button {
                let term = [entity.subtitle, entity.name].filter { !$0.isEmpty }.joined(separator: " ")
                remember(term)
                query = term
                kind = .songs
                if let matching = SearchScope.allCases.first(where: { $0.source == entity.source }) {
                    scope = matching
                }
            } label: {
                HStack(spacing: 11) {
                    SearchArtwork(entity: entity, artist: artist)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entity.name).font(.subheadline.weight(.semibold))
                        Text([entity.subtitle, entity.source.name].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                }.multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Искать треки на этой площадке")
            Link(destination: entity.link) {
                Image(systemName: "arrow.up.right.square").frame(width: 44, height: 44)
            }.accessibilityLabel("Открыть в \(entity.source.name)")
        }
    }

    private func searchRow(_ track: Track) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TrackRow(track: track) {
                remember(query)
                player.startWave(track)
            }
            if track.source.referenceOnly, let url = track.permalink {
                Link(destination: url) {
                    Label("Открыть в \(track.source.name)", systemImage: "arrow.up.right.square")
                        .font(.caption.weight(.semibold)).frame(minHeight: 44)
                }.padding(.leading, 56)
            }
        }
    }

    private var noMatches: some View {
        EmptyBlock(title: "Ничего не найдено",
                   description: "Измените запрос или выберите другую площадку.", icon: "magnifyingglass")
    }

    private func collectionRow(_ name: String, detail: String, cover: Track?, round: Bool) -> some View {
        HStack(spacing: 12) {
            Art(track: cover, size: 50, radius: round ? 25 : 10)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 3)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
        }.multilineTextAlignment(.leading).contentShape(Rectangle())
    }

    private var matchingLists: [Playlist] {
        let term = query.folded
        guard scope.showsLists, !term.isEmpty else { return [] }
        return player.library.lists.filter { $0.title.folded.contains(term) }
    }

    private func groupedTracks(by kind: SearchKind) -> [SearchFolder] {
        let artist = kind == .artists
        let rows = page.items.filter { !(artist ? $0.artist : $0.album).trimmed.isEmpty }
        let grouped = Dictionary(grouping: rows) { item in
            artist ? item.artist.folded : item.album.folded + "|" + item.artist.folded
        }
        let term = query.folded
        let folders: [SearchFolder] = grouped.compactMap { key, values in
            guard let first = values.first else { return nil }
            let name = artist ? first.artist : first.album
            let detail = artist ? "Треков в результатах · \(values.count)" : first.artist
            return SearchFolder(id: key, title: name, detail: detail, tracks: values)
        }
        return folders.sorted { lhs, rhs in
            let left = lhs.title.folded.contains(term)
            let right = rhs.title.folded.contains(term)
            if left != right { return left }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    @MainActor private func search(_ key: SearchRequest) async {
        guard !Task.isCancelled, key == request else { return }
        moreOperation?.cancel()
        moreOperation = nil
        busy = false
        page = SearchPage()
        libraryHits = []
        guard !key.query.isEmpty else { return }
        let hits = await Self.localMatches(key, in: player.library)
        guard !Task.isCancelled, key == request else { return }
        libraryHits = hits
        if key.scope.showsLists || key.scope == .files { page.items = hits }
        guard key.scope.searchesWeb else { return }
        busy = true
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        guard !Task.isCancelled, key == request else { return }
        var result = await player.catalog.discover(key.query, source: key.scope.source, local: []) { update in
            guard !Task.isCancelled, key == request else { return }
            var preview = update
            if key.scope == .all { preview.items = (hits + preview.items).unique() }
            page = preview
        }
        guard !Task.isCancelled, key == request else { return }
        let merged = key.scope == .all ? hits + result.items : result.items
        let ordered = await Self.ranked(merged, query: key.query)
        guard !Task.isCancelled, key == request else { return }
        result.items = ordered
        page = result
        busy = false
    }

    @MainActor private func loadMore(_ key: SearchRequest) {
        guard moreOperation == nil, !busy, canLoadMore, let category = currentCategory else { return }
        let current = page
        moreOperation = Task {
            let response = await player.catalog.discover(key.query, source: key.scope.source, local: [],
                                                         category: category, after: current)
            guard !Task.isCancelled, key == request else { return }
            page = response
            moreOperation = nil
        }
    }

    private nonisolated static func localMatches(_ key: SearchRequest, in library: Library) async -> [Track] {
        let local = key.scope == .files ? library.files : library.all
        guard !Task.isCancelled else { return [] }
        return local.matching(key.query).unique()
    }

    // One normalization pass off the main actor. Preserve each catalogue's order
    // inside equal ranks, preferring saved copies when the network returns the same ID.
    private nonisolated static func ranked(_ items: [Track], query: String) async -> [Track] {
        let term = query.folded
        var ranks = Array(repeating: [Track](), count: 4)
        for item in items.unique() {
            if Task.isCancelled { return [] }
            let title = item.title.folded
            if title == term { ranks[0].append(item) }
            else if title.hasPrefix(term) { ranks[1].append(item) }
            else if item.artist.folded == term || item.album.folded == term { ranks[2].append(item) }
            else { ranks[3].append(item) }
        }
        return ranks.flatMap { $0 }
    }

    private func remember(_ text: String) {
        let term = text.trimmed
        guard !term.isEmpty else { return }
        let previous = player.library.queries.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
        player.library.queries = [term] + Array(previous.prefix(19))
    }
}

struct ExploreView: View {
    @EnvironmentObject private var player: Player
    let choose: (String) -> Void

    private struct Mood: Identifiable {
        let name: String
        let symbol: String
        let color: Int
        var id: String { name }
        init(_ name: String, _ symbol: String, _ color: Int) {
            self.name = name
            self.symbol = symbol
            self.color = color
        }
    }

    private static let moods = [
        Mood("Для тебя", "waveform", 0xCC6A55), Mood("Спорт", "figure.run", 0x86B890),
        Mood("За рулём", "car.fill", 0x6A88B0), Mood("Для работы", "headphones", 0x9C8AC0),
        Mood("Электроника", "slider.vertical.3", 0x8090C8), Mood("Хип-хоп", "music.mic", 0xD0A060),
        Mood("Рок", "guitars.fill", 0xC07A92), Mood("Джаз", "pianokeys", 0x7AAED0),
        Mood("Инди", "music.quarternote.3", 0x86B890), Mood("Классика", "music.note.list", 0x9C8AC0)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Настроения и жанры").font(.title3.bold())
            LazyVGrid(columns: [.init(.flexible(), spacing: 12), .init(.flexible())], spacing: 12) {
                ForEach(Array(Self.moods.enumerated()), id: \.element.id) { index, mood in
                    Button {
                        if index == 0 { player.startWave() } else { choose(mood.name) }
                    } label: {
                        sleeve(mood, index: index)
                    }.buttonStyle(.plain)
                    .accessibilityHint(index == 0 ? "Запустить RX Wave" : "Искать по этому запросу")
                }
            }
            NavigationLink { SpotifyChartView() } label: {
                HStack(spacing: 12) {
                    Image("SpotifyLogo").renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(Color(rgb: 0x1ed760)).frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Top 50 · Global").font(.headline)
                        Text("Чарт Spotify").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                }.padding(13).glass(18)
            }.buttonStyle(.plain)
            chart
        }
        .task {
            if player.chart.isEmpty && player.chartError == nil { await player.loadChart() }
        }
    }

    // ExploreScreen.kt uses a 28% stripe, a duotone cover and a 1.72:1 sleeve.
    private func sleeve(_ mood: Mood, index: Int) -> some View {
        let color = Color(rgb: mood.color)
        return Color.clear.aspectRatio(1.72, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width * 0.72
                    let side = max(width, proxy.size.height)
                    ZStack {
                        color.brightness(-0.08)
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            ZStack {
                                if index == 0 {
                                    artworkSymbol(mood.symbol, color: color)
                                } else if player.chart.indices.contains(index - 1) {
                                    Art(track: player.chart[index - 1], size: side, radius: 0)
                                        .saturation(0).contrast(1.12).brightness(0.10)
                                        .colorMultiply(color).overlay(color.opacity(0.21))
                                } else {
                                    artworkSymbol(mood.symbol, color: color)
                                }
                            }.frame(width: width, height: proxy.size.height).clipped()
                        }
                        LinearGradient(stops: [.init(color: .black.opacity(0.38), location: 0),
                                               .init(color: .clear, location: 0.75)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                Text(mood.name).font(.headline.weight(.bold)).foregroundStyle(.white)
                    .multilineTextAlignment(.leading).lineLimit(2).minimumScaleFactor(0.78)
                    .shadow(color: .black.opacity(0.42), radius: 3, y: 1)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
    }

    private func artworkSymbol(_ name: String, color: Color) -> some View {
        ZStack(alignment: .bottomTrailing) {
            LinearGradient(colors: [color, color.opacity(0.32)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(.black)
            Image(systemName: name).font(.system(size: 54, weight: .bold)).foregroundStyle(.white.opacity(0.45))
                .rotationEffect(.degrees(-12)).offset(x: -9, y: -3).accessibilityHidden(true)
        }
    }

    @ViewBuilder private var chart: some View {
        if !player.chart.isEmpty {
            NavigationLink { TrackPage(title: "В чарте", collection: .shelf(player.chart)) } label: {
                HStack(spacing: 7) {
                    Text("В чарте").font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44)
            }.buttonStyle(.plain)
            TrackRows(items: Array(player.chart.prefix(25)), radio: true)
        } else if player.fetchingChart {
            HStack(spacing: 10) {
                ProgressView()
                Text("Загружаем чарт…").font(.subheadline).foregroundStyle(.secondary)
            }.frame(minHeight: 44)
        } else if let reason = player.chartError {
            VStack(alignment: .leading, spacing: 5) {
                Text("В чарте").font(.title3.bold())
                Text(reason).font(.footnote).foregroundStyle(.secondary)
                Button("Повторить") { Task { await player.loadChart() } }.frame(minHeight: 44)
            }
        }
    }
}

private struct SpotifyChartView: View {
    @EnvironmentObject private var player: Player
    @State private var rows: [Track] = []
    @State private var warning = ""
    @State private var retry = 0
    @State private var loading = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let url = URL(string: "https://open.spotify.com/playlist/" + AccountIntegration.spotifyChartID) {
                    Link(destination: url) {
                        Label("Открыть чарт в Spotify", systemImage: "arrow.up.right.square")
                            .font(.subheadline.bold()).frame(minHeight: 44)
                    }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                } else if !warning.isEmpty {
                    Text(warning).font(.callout).foregroundStyle(.secondary)
                    NavigationLink { SourceView(source: .spotify) } label: {
                        Label("Аккаунт Spotify", systemImage: "person.crop.circle").frame(minHeight: 44)
                    }
                    Button("Повторить") { retry += 1 }.frame(minHeight: 44)
                } else {
                    TrackRows(items: rows)
                }
            }.pagePadding()
        }
        .background(Color.rxGround)
        .navigationTitle("Top 50 · Global")
        .task(id: retry) {
            guard rows.isEmpty else { return }
            loading = true
            warning = ""
            defer { loading = false }
            do {
                let items = try await player.catalog.spotifyCharts()
                try Task.checkCancellation()
                rows = items
            } catch {
                if !Task.isCancelled { warning = error.localizedDescription }
            }
        }
    }
}
