import Combine
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var player: Player
    @AppStorage("jam.nickname") private var nickname = ""
    let add: () -> Void
    let search: () -> Void
    let wave: () -> Void
    @State private var section = 0
    @State private var feed = HomeFeed()
    @State private var artistRadio: ArtistRadio?
    @State private var refreshID = 0
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Доброе утро"
        case 12..<18: "Добрый день"
        case 18..<23: "Добрый вечер"
        default: "Доброй ночи"
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header.padding(.horizontal, 16).padding(.top, 6)
                WaveBanner(open: wave)
                    .padding(.horizontal, 16).padding(.top, 12)
                filters.padding(.top, 14)
                if section == 2 {
                    collections.padding(.top, 12)
                } else {
                    if section == 0 { quickGrid.padding(.top, 12) }
                    music.padding(.top, 18)
                }
            }
            .padding(.bottom, 24)
        }
        .background(Color.rxGround)
        .toolbar(.hidden, for: .navigationBar)
        .onReceive(player.$library) { _ in refreshID &+= 1 }
        .onReceive(player.$chart) { _ in refreshID &+= 1 }
        .task(id: refreshID) {
            let library = player.library
            let chart = player.chart
            let updated = await Task.detached(priority: .userInitiated) {
                HomeFeed.make(library: library, chart: chart)
            }.value
            if !Task.isCancelled { feed = updated }
        }
        .task(id: feed.seed?.id) {
            artistRadio = nil
            guard let seed = feed.seed, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            let info = try? await player.catalog.yandex.artistRadio(seed)
            if !Task.isCancelled { artistRadio = info }
        }
        .task { if player.chart.isEmpty { await player.loadChart() } }
        .refreshable { await player.loadChart() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                if !nickname.trimmed.isEmpty {
                    Text(greeting + ",").font(.subheadline).foregroundStyle(.secondary)
                }
                Text(nickname.trimmed.isEmpty ? greeting : nickname.trimmed)
                    .font(.system(.largeTitle, design: .default, weight: .heavy))
                    .tracking(-0.9).minimumScaleFactor(0.7).lineLimit(1)
            }
            Spacer(minLength: 0)
            NavigationLink { TrackPage(title: "История", collection: .recent) } label: {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 21, weight: .medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("История")
            NavigationLink { AccountsView() } label: {
                Image("RXGlyph").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 24, height: 24).foregroundStyle(Color.rxGround)
                    .frame(width: 37, height: 37).background(Color.rxInk, in: Circle())
                    .frame(width: 44, height: 44)
            }.accessibilityLabel("Аккаунты и источники")
        }.buttonStyle(.plain)
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(["Все", "Музыка", "Плейлисты"].enumerated()), id: \.offset) { i, text in
                    Button {
                        withAnimation(reduced ? nil : .easeInOut(duration: 0.18)) { section = i }
                    } label: {
                        Text(text).font(.subheadline.weight(.semibold))
                            .foregroundStyle(section == i ? Color.rxGround : Color.primary)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(section == i ? Color.rxInk : Color.rxPanel, in: Capsule())
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == i ? .isSelected : [])
                }
            }.padding(.horizontal, 16)
        }.scrollIndicators(.hidden)
    }

    private var quickGrid: some View {
        let lib = player.library
        let first = feed.playlists.first
        return LazyVGrid(columns: [.init(.flexible(), spacing: 8), .init(.flexible())], spacing: 8) {
            NavigationLink { TrackPage(title: "Любимое", collection: .likes) } label: {
                QuickTile(title: "Любимое", track: lib.favorites.first, symbol: "star.fill", rgb: 0xaa446c)
            }
            NavigationLink { TrackPage(title: "На iPhone", collection: .files) } label: {
                QuickTile(title: "На iPhone", track: lib.files.first, symbol: "arrow.down.circle.fill", rgb: 0x228982)
            }
            if let recent = lib.recent.first {
                Button { player.play(lib.recent) } label: {
                    QuickTile(title: recent.title, track: recent, symbol: "clock.fill", rgb: 0x4365ba)
                }.contextMenu { TrackActions(track: recent) }
            } else {
                Button(action: add) {
                    QuickTile(title: "Из Файлов", track: nil, symbol: "folder.fill", rgb: 0x3d72b8)
                }
            }
            if let first {
                NavigationLink { TrackPage(title: first.title, collection: .playlist(first.id)) } label: {
                    QuickTile(title: first.title, track: first.items.first, symbol: "music.note.list", rgb: 0x7d60bd)
                }
            } else {
                NavigationLink { AccountsView() } label: {
                    QuickTile(title: "Источники", track: nil, symbol: "square.stack.3d.up.fill", rgb: 0x705db6)
                }
            }
            if !player.chart.isEmpty {
                NavigationLink { TrackPage(title: "Чарт", collection: .shelf(player.chart)) } label: {
                    QuickTile(title: "Чарт", track: player.chart.first, symbol: "chart.bar.fill", rgb: 0x956346)
                }
            } else {
                Button(action: search) {
                    QuickTile(title: "Поиск", track: nil, symbol: "magnifyingglass", rgb: 0x967545)
                }
            }
            NavigationLink { PartyView() } label: {
                QuickTile(title: "Слушать вместе", track: nil, symbol: "person.2.fill", rgb: 0x635887)
            }
        }
        .padding(.horizontal, 16)
        .buttonStyle(.plain)
    }

    private var music: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !feed.discoveries.isEmpty {
                Shelf(title: "Для вас", items: feed.discoveries, radio: true)
            }
            if !feed.replay.isEmpty {
                Shelf(title: "Снова в эфире", items: feed.replay)
            }
            if let radio = artistRadio, !radio.similar.isEmpty {
                ArtistShelf(title: "Похожие исполнители", caption: "По исполнителю " + radio.artist.name,
                            cards: radio.similar)
            }
            if !player.library.recent.isEmpty { RecentShelf() }
            if !player.chart.isEmpty {
                Shelf(title: "Чарт Яндекс Музыки", items: player.chart)
            } else if player.fetchingChart {
                ProgressView("Загружаем чарт…").controlSize(.small).frame(maxWidth: .infinity, minHeight: 60)
            } else if player.chartError != nil {
                Button { Task { await player.loadChart() } } label: {
                    Label("Обновить недоступный чарт", systemImage: "arrow.clockwise")
                        .font(.subheadline).frame(minHeight: 44)
                }.padding(.horizontal, 16)
            }
            if !feed.circle.isEmpty {
                ArtistShelf(title: player.library.all.isEmpty ? "Артисты чарта" : "Ваши исполнители",
                            caption: nil, cards: feed.circle)
            }
            if !player.library.files.isEmpty { Shelf(title: "На iPhone", items: player.library.files) }
            if player.library.recent.isEmpty && player.library.favorites.isEmpty {
                Button(action: search) {
                    Label("Найти любимую музыку", systemImage: "magnifyingglass")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 16).glass(18)
                }.padding(.horizontal, 16)
            }
        }
    }

    private var collections: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            NavigationLink { TrackPage(title: "Любимое", collection: .likes) } label: {
                Label("Любимое", systemImage: "star.fill").font(.headline).frame(minHeight: 44)
            }
            ForEach(feed.playlists) { list in
                NavigationLink { TrackPage(title: list.title, collection: .playlist(list.id)) } label: {
                    HStack(spacing: 12) {
                        Art(track: list.items.first, size: 60, radius: 12)
                        VStack(alignment: .leading) {
                            Text(list.title).font(.headline).lineLimit(2)
                            Text("Треков · \(list.items.count)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if list.pinned { Image(systemName: "pin.fill") }
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            NavigationLink { AccountsView() } label: {
                Label("Импортировать плейлист", systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
        }.buttonStyle(.plain).padding(.horizontal, 16)
    }
}

private struct QuickTile: View {
    let title: String
    let track: Track?
    let symbol: String
    let rgb: Int

    var body: some View {
        HStack(spacing: 8) {
            if let track { Art(track: track, size: 64, radius: 0) }
            else {
                Image(systemName: symbol).font(.system(size: 23, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(LinearGradient(colors: [Color(rgb: rgb), Color(rgb: rgb).opacity(0.64)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            Text(title).font(.system(.footnote, weight: .semibold)).lineLimit(2).minimumScaleFactor(0.84)
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 7)
        }.frame(height: 64).contentShape(Rectangle()).clipShape(.rect(cornerRadius: 16)).glass(16)
            .accessibilityElement(children: .ignore).accessibilityLabel(title)
    }
}

struct Shelf: View {
    @EnvironmentObject private var player: Player
    let title: String
    let items: [Track]
    var radio = false
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            NavigationLink { TrackPage(title: title, collection: .shelf(items)) } label: {
                HStack(spacing: 6) {
                    Text(title).font(.title3.bold()).lineLimit(2).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.horizontal, 16)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(Array(items.prefix(14).enumerated()), id: \.offset) { i, track in
                        Button {
                            if radio { player.startWave(track) }
                            else { player.play(items, from: i) }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Art(track: track, size: 150, radius: 16).padding(.bottom, 4)
                                Text(track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(width: 150, alignment: .leading)
                        }.buttonStyle(.plain).contextMenu { TrackActions(track: track) }
                    }
                }.scrollTargetLayout()
            }.contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned).scrollIndicators(.hidden)
        }
    }
}

private struct RecentShelf: View {
    @EnvironmentObject private var player: Player
    var body: some View {
        let items = Array(player.library.recent.prefix(12))
        return VStack(alignment: .leading, spacing: 8) {
            NavigationLink { TrackPage(title: "История", collection: .recent) } label: {
                HStack {
                    Text("Недавние").font(.title3.bold())
                    Image(systemName: "chevron.right").font(.subheadline.bold()).foregroundStyle(.secondary)
                }.frame(minHeight: 44)
            }.buttonStyle(.plain).padding(.horizontal, 16)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(0..<((items.count + 3) / 4), id: \.self) { col in
                        VStack(spacing: 5) {
                            ForEach(Array(items.indices.dropFirst(4 * col).prefix(4)), id: \.self) { i in
                                TrackRow(track: items[i]) { player.play(items, from: i) }
                            }
                        }.containerRelativeFrame(.horizontal) { width, _ in min(400, width * 0.88) }
                    }
                }.scrollTargetLayout()
            }.contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned).scrollIndicators(.hidden)
        }
    }
}

struct ArtistShelf: View {
    let title: String
    let caption: String?
    let cards: [ArtistCard]
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.bold())
                if let caption { Text(caption).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
            }.padding(.horizontal, 16)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(cards) { artist in
                        NavigationLink { ArtistPage(artist: artist) } label: {
                            VStack(spacing: 9) {
                                ArtistImage(card: artist, edge: 108)
                                Text(artist.name).font(.subheadline.weight(.medium)).lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }.frame(width: 111)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 16)
            }.scrollIndicators(.hidden)
        }
    }
}

private struct ArtistImage: View {
    let card: ArtistCard
    let edge: CGFloat
    var body: some View {
        let artwork = card.cover ?? Track(source: .yandex, key: card.catalogID ?? card.id,
                                          title: card.name, artist: card.name, artwork: card.picture)
        return Art(track: artwork, size: edge, radius: edge / 2).clipShape(Circle())
    }
}

private struct ArtistPage: View {
    @EnvironmentObject var player: Player
    let artist: ArtistCard
    @State private var radio: ArtistRadio?
    @State private var pending = true
    @State private var problem: String?

    @ViewBuilder private func actions(_ items: [Track], seed: Track) -> some View {
        Button { player.play(items) } label: {
            Label("Слушать", systemImage: "play.fill").frame(minHeight: 32)
        }
        Button { player.startWave(seed) } label: {
            Label("RX Wave", systemImage: "waveform").frame(minHeight: 32)
        }
    }

    var body: some View {
        let pool = (player.library.all + player.chart).filter {
            $0.artist.components(separatedBy: ", ").contains { $0.folded == artist.id }
        }
        let items = (pool + (radio?.popular ?? [])).unique()
        return ScrollView {
            VStack(spacing: 16) {
                ArtistImage(card: radio?.artist ?? artist, edge: 160)
                Text(artist.name).font(.title.bold()).multilineTextAlignment(.center).padding(.horizontal, 16)
                if let seed = items.first {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { actions(items, seed: seed) }.fixedSize()
                        VStack(spacing: 8) { actions(items, seed: seed) }
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.horizontal, 16)
                    TrackRows(items: items).padding(.horizontal, 16)
                }
                if pending { ProgressView() }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                if let others = radio?.similar, !others.isEmpty {
                    ArtistShelf(title: "Похожие исполнители", caption: nil, cards: others)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: artist.id) {
            defer { pending = false }
            guard artist.catalogID != nil || artist.cover?.source == .yandex else { return }
            do { radio = try await player.catalog.yandex.artistRadio(artist) }
            catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
