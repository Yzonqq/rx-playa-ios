import SwiftUI
import UniformTypeIdentifiers

func trackCountLabel(_ count: Int) -> String {
    let word: String
    switch (count % 100, count % 10) {
    case (11...14, _): word = "треков"
    case (_, 1): word = "трек"
    case (_, 2...4): word = "трека"
    default: word = "треков"
    }
    return "\(count.formatted()) \(word)"
}

enum MusicImport {
    static var types: [UTType] {
        [.mp3, .wav, UTType(filenameExtension: "flac") ?? .audio, .mpeg4Audio, .aiff, .audio]
    }
    @MainActor static func run(_ urls: [URL], into player: Player, progress: (String) -> Void) async throws {
        var items = [Track]()
        var errors = [String]()
        for (i, url) in urls.enumerated() {
            progress("Импорт · \(i + 1) из \(urls.count)")
            do { items.append(try await LocalFiles.importFile(url)) }
            catch { errors.append(url.lastPathComponent) }
        }
        player.library.files = (items + player.library.files).unique()
        if !errors.isEmpty {
            throw RXError.message("Не удалось импортировать \(errors.count) файлов. " + errors.prefix(3).joined(separator: ", "))
        }
    }
}

struct TrackRow: View {
    @EnvironmentObject var player: Player
    let track: Track
    var listID: UUID? = nil
    var action: () -> Void
    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 8) {
                    Art(track: track, size: 48, radius: 9)
                        .overlay {
                            if player.current?.id == track.id {
                                RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.44))
                                    .overlay { Image(systemName: "waveform").foregroundStyle(.white) }
                            }
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.subheadline.weight(.semibold))
                            .foregroundStyle(player.current?.id == track.id ? Color.accentColor : Color.primary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Image(systemName: track.localFile == nil ? track.source.symbol : "arrow.down.circle.fill")
                                .font(.caption2).accessibilityLabel(track.source.name)
                            Text(track.artist).font(.subheadline)
                        }.foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                }.frame(minHeight: 52).contentShape(Rectangle())
            }.buttonStyle(.plain).contextMenu { TrackActions(track: track) }
            if player.downloaded.contains(track.id) {
                ProgressView().controlSize(.small).frame(width: 44)
            }
            else if player.liked(track) {
                IconAction(title: "Убрать из любимого", icon: "star.fill", size: 17) {
                    player.toggleLike(track)
                }.foregroundStyle(Color.accentColor)
            }
            Menu {
                TrackActions(track: track)
                if let listID {
                    Button("Убрать из плейлиста", role: .destructive) {
                        if let i = player.library.lists.firstIndex(where: { $0.id == listID }),
                           let n = player.library.lists[i].items.firstIndex(of: track) {
                            player.library.lists[i].items.remove(at: n)
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 46).contentShape(Rectangle())
            }.accessibilityLabel("Действия с треком")
        }
    }
}

struct TrackActions: View {
    @EnvironmentObject var player: Player
    let track: Track
    var body: some View {
        Button { player.toggleLike(track) } label: {
            Label(player.liked(track) ? "Убрать из любимого" : "В любимое", systemImage: "star")
        }
        Button { player.selectedForList = track } label: { Label("В плейлист", systemImage: "text.badge.plus") }
        Button { player.startWave(track) } label: { Label("RX Wave по треку", systemImage: "waveform") }
        Button { player.enqueue(track, next: true) } label: { Label("Играть дальше", systemImage: "text.insert") }
        Button { player.enqueue(track, next: false) } label: { Label("В конец очереди", systemImage: "text.append") }
        if let link = track.permalink {
            Link("Открыть в " + track.source.name, destination: link)
            ShareLink(item: link)
        }
        if player.library.automaticCopies?.contains(track.id) == true {
            Button { player.keepOffline(track) } label: {
                Label("Оставить при очистке кэша", systemImage: "pin")
            }
        }
        if track.source != .youtube && track.localFile == nil && !player.library.files.contains(where: { $0.id == track.id }) {
            Button { Task { await player.download(track) } } label: {
                Label("Скачать на iPhone", systemImage: "arrow.down.circle")
            }
        }
        Button(role: .destructive) { player.dislike(track) } label: {
            Label("Не включать в волне", systemImage: "hand.thumbsdown")
        }
    }
}

struct TrackRows: View {
    @EnvironmentObject private var player: Player
    let items: [Track]
    var radio = false
    var listID: UUID? = nil
    var body: some View {
        LazyVStack(spacing: 8) {
            ForEach(items.indices, id: \.self) { i in
                TrackRow(track: items[i], listID: listID) {
                    if radio { player.startWave(items[i]) }
                    else { player.play(items, from: i) }
                }
            }
        }
    }
}

enum CollectionKind {
    case likes, files, recent, blocked, top, playlist(UUID), shelf([Track])
}

struct TrackPage: View {
    @EnvironmentObject private var player: Player
    let title: String
    let collection: CollectionKind
    @State private var filter = ""
    @State private var sort = 0
    @State private var confirm: Track?
    @State private var batch: Task<Void, Never>?
    @State private var localOnly = false

    private var isFiles: Bool { if case .files = collection { return true }; return false }
    private var isLikes: Bool { if case .likes = collection { return true }; return false }
    private var listID: UUID? { if case .playlist(let id) = collection { return id }; return nil }
    private var rows: [Track] {
        let lib = player.library
        let tracks: [Track]
        switch collection {
        case .likes: tracks = lib.favorites
        case .files: tracks = lib.files
        case .recent: tracks = lib.recent
        case .blocked: tracks = lib.disliked
        case .top: tracks = lib.recent.sorted { lib.plays[$0.id, default: 0] > lib.plays[$1.id, default: 0] }
        case .playlist(let id): tracks = lib.lists.first { $0.id == id }?.items ?? []
        case .shelf(let list): tracks = list
        }
        let visible = tracks.matching(filter)
        if sort == 1 { return visible.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
        if sort == 2 { return visible.sorted { $0.artist.localizedStandardCompare($1.artist) == .orderedAscending } }
        return visible
    }

    var body: some View {
        let items = rows
        let saved = Set(player.library.files.map(\.id))
        let copies = items.filter { saved.contains($0.id) }
        let songs = localOnly ? copies : items
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if case .blocked = collection {
                    ForEach(songs) { item in
                        Button {
                            player.undoDislike(item)
                        } label: {
                            Label(item.title + " · " + item.artist, systemImage: "minus.circle.fill")
                                .multilineTextAlignment(.leading).frame(minHeight: 44)
                        }.accessibilityHint("Снять дизлайк")
                    }
                } else if !items.isEmpty {
                    playBar(songs, all: items, saved: saved, copied: copies.count)
                        .padding(.bottom, 8)
                    if isFiles {
                        ForEach(songs.indices, id: \.self) { i in
                            let track = songs[i]
                            HStack(spacing: 0) {
                                TrackRow(track: track) { player.play(songs, from: i) }
                                IconAction(title: "Удалить копию", icon: "trash", size: 17) { confirm = track }
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else { TrackRows(items: songs, listID: listID) }
                }
                if songs.isEmpty { empty }
            }.pagePadding()
        }
        .navigationTitle(isLikes ? "Любимое" : title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isLikes {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink { AccountsView() } label: { Image(systemName: "square.and.arrow.down") }
                        .accessibilityLabel("Импортировать любимое")
                }
            }
        }
        .searchable(text: $filter, prompt: "В коллекции")
        .confirmationDialog("Удалить копию с iPhone?", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }
        ), titleVisibility: .visible, presenting: confirm) { track in
            Button("Удалить копию", role: .destructive) { player.removeCopy(track) }
        } message: { _ in Text("Исходник в приложении «Файлы» останется на месте.") }
    }

    @ViewBuilder private var empty: some View {
        if !filter.isEmpty {
            EmptyBlock(title: "Совпадений нет", description: "Попробуйте другое название или имя исполнителя.")
        } else if localOnly {
            EmptyBlock(title: "Нет загруженных треков", description: "Отключите фильтр или скачайте музыку на iPhone.")
            Button("Все треки") { localOnly = false }.frame(minHeight: 44)
        } else if isLikes {
            EmptyBlock(title: "Сохраните первый трек", description: "Нажмите звезду в плеере или перенесите любимые треки из подключённых сервисов.", icon: "star")
            NavigationLink { AccountsView() } label: {
                Label("Импортировать любимое", systemImage: "square.and.arrow.down")
            }.buttonStyle(.bordered).frame(maxWidth: .infinity, minHeight: 44)
        } else if case .blocked = collection {
            EmptyBlock(title: "Дизлайков нет", description: "Здесь можно вернуть трек в RX Wave.", icon: "hand.thumbsdown")
        } else {
            EmptyBlock(title: "Пока пусто", description: isFiles ? "Добавьте аудио через «Файлы» в медиатеке." :
                        "Ищите музыку на вкладке «Поиск» или добавьте её в медиатеку.")
        }
    }

    private func playBar(_ songs: [Track], all: [Track], saved: Set<String>, copied: Int) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                if isLikes {
                    FavoriteTile(size: 60)
                } else {
                    Art(track: all.first, size: 60, radius: 12)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(isLikes ? "Любимое" : title).font(.title3.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    Text(trackCountLabel(songs.count)).font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                IconAction(title: "Перемешать", icon: "shuffle") { player.play(songs.shuffled()) }
                    .disabled(songs.isEmpty)
                Button { player.play(songs) } label: {
                    Label("Слушать", systemImage: "play.fill")
                        .font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Color.rxGround)
                        .background(Color.rxInk, in: Capsule())
                }.buttonStyle(.plain).disabled(songs.isEmpty)
                Menu {
                    Picker("Сортировка", selection: $sort) {
                        Text(isLikes ? "По порядку лайков" : "По порядку").tag(0)
                        Text("Название").tag(1)
                        Text("Исполнитель").tag(2)
                    }
                    if !isFiles { Toggle("Только на iPhone", isOn: $localOnly) }
                } label: {
                    Image(systemName: localOnly ? "line.3.horizontal.decrease.circle.fill" : "arrow.up.arrow.down")
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Сортировка и фильтр")
            }
            if !isFiles && all.contains(where: { $0.source != .youtube }) {
                let eligible = all.filter { $0.source != .youtube }
                Divider()
                Button {
                    if let batch {
                        batch.cancel()
                        self.batch = nil
                    } else {
                        let missing = eligible.unique().filter { !saved.contains($0.id) }
                        for track in eligible where player.library.automaticCopies?.contains(track.id) == true {
                            player.keepOffline(track)
                        }
                        batch = Task {
                            for track in missing where !Task.isCancelled { await player.download(track) }
                            if !Task.isCancelled { batch = nil }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: batch != nil ? "stop.circle" :
                              (copied == eligible.count ? "checkmark.circle.fill" : "arrow.down.circle"))
                        Text(batch != nil ? "Остановить" : (copied == eligible.count ? "На iPhone" : "Скачать все"))
                        Spacer(minLength: 0)
                        Text("\(copied) / \(eligible.count)").monospacedDigit().foregroundStyle(.secondary)
                    }.font(.subheadline.weight(.medium)).frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(batch == nil && copied == eligible.count)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, isFiles ? 12 : 4)
        .glass(22)
    }
}

private struct FavoriteTile: View {
    let size: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(LinearGradient(colors: [Color(rgb: 0xf76179), Color.rxHeart, Color(rgb: 0x9a194d)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "star.fill").font(.system(size: size * 0.46)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

struct LibraryView: View {
    @EnvironmentObject var player: Player
    @Environment(\.dynamicTypeSize) private var type
    let add: () -> Void
    @State private var create = false
    @State private var name = ""
    @State private var destination: Destination?
    @State private var deleting: Playlist?
    @AppStorage("library.playlistSort") private var sort = 0

    private enum Destination: String, Identifiable, Hashable {
        case likes = "Любимое"
        case device = "На iPhone"
        case accounts = "Источники и импорт"
        case artists = "Исполнители"
        case albums = "Альбомы"
        case history = "История"
        case often = "Чаще всего"
        case party = "Слушать вместе"
        var id: String { rawValue }
    }

    private var playlists: [Playlist] {
        player.library.lists.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            switch sort {
            case 1: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case 2: return a.items.count > b.items.count
            default: return false
            }
        }
    }

    var body: some View {
        List {
            VStack(alignment: .leading, spacing: 8) {
                favorites
                actions
                playlistControls
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(.init(top: 8, leading: 16, bottom: 0, trailing: 16))

            if player.library.lists.isEmpty {
                Button { create = true } label: {
                    Label("Создать плейлист", systemImage: "plus.circle.fill")
                        .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.rxPanel, in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                .listRowInsets(.init(top: 4, leading: 16, bottom: 8, trailing: 16))
            } else {
                ForEach(playlists) { list in
                    NavigationLink {
                        TrackPage(title: list.title, collection: .playlist(list.id))
                    } label: {
                        HStack(spacing: 8) {
                            Art(track: list.items.first, size: 52, radius: 11)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(list.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                                Text(trackCountLabel(list.items.count)).font(.caption).foregroundStyle(.secondary)
                            }
                            if list.pinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(.init(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .swipeActions { playlistActions(list) }
                    .contextMenu { playlistActions(list) }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .navigationTitle("Медиатека")
        .navigationDestination(item: $destination) { page in destinationView(page) }
        .alert("Новый плейлист", isPresented: $create) {
            TextField("Название", text: $name)
            Button("Создать") {
                player.library.lists.insert(Playlist(title: name.trimmed, items: []), at: 0)
                name = ""
            }.disabled(name.trimmed.isEmpty)
            Button("Отмена", role: .cancel) { name = "" }
        }
        .confirmationDialog("Удалить плейлист?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { list in
            Button("Удалить", role: .destructive) { player.library.lists.removeAll { $0.id == list.id } }
        } message: { list in Text("«\(list.title)» исчезнет из медиатеки. Файлы останутся на iPhone.") }
    }

    private var favorites: some View {
        let songs = player.library.favorites
        return HStack(spacing: 8) {
            Button { destination = .likes } label: {
                HStack(spacing: 12) {
                    FavoriteTile(size: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("Любимое").font(.title3.bold())
                            Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                        }
                        Text(trackCountLabel(songs.count)).font(.subheadline).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .accessibilityLabel("Любимое, \(trackCountLabel(songs.count))")
            .accessibilityIdentifier("library.favorites")
            if songs.isEmpty {
                IconAction(title: "Импортировать любимое", icon: "square.and.arrow.down") {
                    destination = .accounts
                }.background(Color.rxPanel, in: Circle())
            } else {
                IconAction(title: "Слушать любимое", icon: "play.fill", size: 18) { player.play(songs) }
                    .foregroundStyle(Color.rxGround).background(Color.rxInk, in: Circle())
                    .accessibilityIdentifier("library.favorites.play")
            }
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(12)
        .glass(22)
    }

    private var actions: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: type.isAccessibilitySize ? 1 : 2)
        return VStack(spacing: 8) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                tile(.device, icon: "arrow.down.circle", count: player.library.files.count)
                Button(action: add) { tileLabel("Из «Файлов»", icon: "folder.badge.plus") }
                    .accessibilityLabel("Добавить из «Файлов»")
                tile(.artists, icon: "music.mic")
                tile(.albums, icon: "opticaldisc")
                tile(.history, icon: "clock")
                tile(.often, icon: "chart.bar.fill")
            }
            VStack(spacing: 0) {
                link(.accounts, icon: "square.stack.3d.up")
                Divider().padding(.leading, 44)
                link(.party, icon: "person.2.fill")
            }
            .background(Color.rxPanel, in: .rect(cornerRadius: 16))
        }.buttonStyle(.plain)
    }

    private func tile(_ page: Destination, icon: String, count: Int? = nil) -> some View {
        Button { destination = page } label: { tileLabel(page.rawValue, icon: icon, count: count) }
    }

    private func tileLabel(_ title: String, icon: String, count: Int? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 20)
            Text(title).font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            if let count, count > 0 {
                Text(count.formatted()).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background(Color.rxPanel, in: .rect(cornerRadius: 15))
        .contentShape(Rectangle())
    }

    private func link(_ page: Destination, icon: String) -> some View {
        Button { destination = page } label: {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 24)
                Text(page.rawValue).font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).frame(minHeight: 48).contentShape(Rectangle())
        }
    }

    private var playlistControls: some View {
        HStack(spacing: 0) {
            Text("Плейлисты").font(.title3.bold())
            Spacer()
            Menu {
                Picker("Сортировка", selection: $sort) {
                    Text("По порядку добавления").tag(0)
                    Text("Название").tag(1)
                    Text("Количество треков").tag(2)
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down").frame(width: 44, height: 44)
            }.accessibilityLabel("Сортировка плейлистов")
            IconAction(title: "Создать плейлист", icon: "plus") { create = true }
        }
        .padding(.top, 8)
    }

    @ViewBuilder private func playlistActions(_ list: Playlist) -> some View {
        Button(role: .destructive) { deleting = list } label: { Label("Удалить", systemImage: "trash") }
        Button {
            if let i = player.library.lists.firstIndex(where: { $0.id == list.id }) {
                player.library.lists[i].pinned.toggle()
            }
        } label: {
            Label(list.pinned ? "Открепить" : "Закрепить", systemImage: list.pinned ? "pin.slash" : "pin")
        }.tint(.orange)
    }

    @ViewBuilder private func destinationView(_ page: Destination) -> some View {
        switch page {
        case .likes: TrackPage(title: page.rawValue, collection: .likes)
        case .device: TrackPage(title: page.rawValue, collection: .files)
        case .accounts: AccountsView()
        case .artists: GroupsView(byArtist: true)
        case .albums: GroupsView(byArtist: false)
        case .history: TrackPage(title: page.rawValue, collection: .recent)
        case .often: ReplayView()
        case .party: PartyView()
        }
    }
}

struct ListPicker: View {
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) var dismiss
    var track: Track
    @State private var name = ""
    var body: some View {
        NavigationStack {
            List {
                HStack {
                    TextField("Новый плейлист", text: $name)
                    Button("Создать") {
                        player.library.lists.insert(Playlist(title: name.trimmed, items: [track]), at: 0)
                        dismiss()
                    }.disabled(name.trimmed.isEmpty)
                }
                ForEach(player.library.lists) { list in
                    Button(list.title) {
                        if let i = player.library.lists.firstIndex(where: { $0.id == list.id }) {
                            player.library.lists[i].items.append(track)
                        }
                        dismiss()
                    }
                }
            }.navigationTitle("В плейлист").navigationBarTitleDisplayMode(.inline)
        }.presentationDetents([.medium, .large])
    }
}
