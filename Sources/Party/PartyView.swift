import SwiftUI

@MainActor
struct PartyView: View {
    @EnvironmentObject private var player: Player
    @ObservedObject private var room = PartyRoom.shared
    @AppStorage("jam.server") private var savedServer = ""
    @AppStorage("jam.nickname") private var nickname = ""
    @State private var server = ""
    @State private var entry = ""

    var body: some View {
        List {
            if let message = room.notice {
                Label(message, systemImage: "info.circle").font(.callout)
            }
            if room.inRoom {
                roomHeader
                playback
                people
            } else if !room.busy {
                connection
            }
            if room.busy {
                HStack {
                    ProgressView()
                    Text(room.inRoom ? "Восстанавливаем связь…" : "Подключаемся…")
                }
            }
            if room.inRoom || room.busy {
                Button(role: .destructive) {
                    room.leave()
                } label: {
                    Label(room.inRoom ? "Выйти из комнаты" : "Отменить", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
        .navigationTitle("Слушать вместе")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if server.isEmpty {
                server = savedServer.isEmpty ? (SocialHTTP.config("RXMusicBackend") ?? "") : savedServer
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func connect(_ code: String?) {
        if let origin = PartyProtocol.baseURL(server) { savedServer = origin.absoluteString }
        room.join(origin: server, name: nickname, input: code, player: player)
    }

    @ViewBuilder private var connection: some View {
        Section {
            TextField("Имя в комнате", text: $nickname)
                .textContentType(.nickname)
            TextField("https://…", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        } header: {
            Text("Ваше имя и сервер RX Playa")
        } footer: {
            Text("Участники видят ваше имя. Для подключения создаются два временных идентификатора. Каждый слушает музыку через свой аккаунт.")
        }
        Section {
            Button { connect(nil) } label: {
                Label("Создать комнату", systemImage: "plus.circle.fill")
            }
        } footer: {
            Text("Вы сами выбираете, когда поделиться треком. Участники получат название, исполнителя, номер трека и позицию.")
        }
        Section {
            TextField("Код комнаты", text: $entry)
                .font(.title3.monospaced().weight(.medium))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .onSubmit { connect(entry) }
            Button { connect(entry) } label: {
                Label("Войти и слушать", systemImage: "person.2.fill")
            }
            .disabled(PartyProtocol.code(entry) == nil)
        } header: {
            Text("Войти по коду")
        } footer: {
            Text("Трек комнаты заменит вашу очередь. Можно отключить синхронизацию в любой момент.")
        }
    }

    private var roomHeader: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Код комнаты").font(.caption).foregroundStyle(.secondary)
                    Text(room.code)
                        .font(.system(.title, design: .monospaced, weight: .bold))
                        .tracking(3)
                        .minimumScaleFactor(0.7)
                        .textSelection(.enabled)
                        .accessibilityLabel(room.code.map { String($0) }.joined(separator: " "))
                }
                Spacer()
                ShareLink(item: room.code) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 44, height: 44)
                        .background(Color.accentColor.opacity(0.12), in: Circle())
                }
                .accessibilityLabel("Поделиться кодом")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .glass(20)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            if room.host {
                Toggle("Управляет только ведущий", isOn: Binding(
                    get: { room.hostOnly }, set: { room.restrict($0) }
                )).disabled(!room.connected)
            }
        } footer: {
            Text("Можно вернуться к плееру. Чтобы отключиться, нажмите «Выйти из комнаты».")
        }
    }

    @ViewBuilder private var playback: some View {
        if room.host {
            Section {
                if let item = player.current, PartyProtocol.Song(item) != nil {
                    HStack(spacing: 12) {
                        Art(track: item, size: 52, radius: 11)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline)
                            Text(item.artist).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Button { room.shareCurrent() } label: {
                        Label("Передать трек из плеера", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(!room.connected || player.loading)
                } else {
                    Text("Выберите трек из Яндекс Музыки, VK или SoundCloud. Локальные файлы остаются на iPhone.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Ваш плеер")
            }
        }
        Section {
            if let state = room.playback, let song = state.track {
                VStack(alignment: .leading, spacing: 4) {
                    Text(song.title).font(.headline)
                    Text(song.artist).font(.subheadline).foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(minutes(room.position))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if room.mayControl {
                    HStack(spacing: 24) {
                        Button { room.seek(by: -15) } label: {
                            Image(systemName: "gobackward.15").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Назад на 15 секунд")
                        Button { room.control(state.isPlaying ? "pause" : "play") } label: {
                            Image(systemName: state.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 44))
                        }
                        .accessibilityLabel(state.isPlaying ? "Пауза" : "Воспроизвести")
                        Button { room.seek(by: 15) } label: {
                            Image(systemName: "goforward.15").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Вперёд на 15 секунд")
                    }
                    .buttonStyle(.borderless)
                    .font(.title2)
                    .frame(maxWidth: .infinity)
                }
                Toggle("Слушать синхронно", isOn: Binding(
                    get: { room.following }, set: { room.follow($0) }
                )).disabled(!room.connected)
            } else {
                Text("Ведущий ещё не выбрал трек.").foregroundStyle(.secondary)
            }
        } header: {
            Text("В комнате")
        }
    }

    private var people: some View {
        Section("Участники · \(room.members.count) из \(room.capacity)") {
            ForEach(room.members) { member in
                HStack {
                    Image(systemName: member.isHost ? "crown.fill" : "person.fill")
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 26)
                    Text(member.displayName + (room.isMe(member) ? " · Вы" : ""))
                    Spacer()
                    Circle()
                        .fill(member.connected ? Color.green : Color.secondary)
                        .frame(width: 9, height: 9)
                        .accessibilityLabel(member.connected ? "В сети" : "Нет связи")
                }
            }
        }
    }
}
