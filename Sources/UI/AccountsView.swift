import SwiftUI
import UniformTypeIdentifiers
import SafariServices

private struct ServiceIcon: View {
    let name: String
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            switch name {
            case Source.yandex.rawValue:
                Color(rgb: 0xffcd38)
                Image(systemName: "asterisk").font(.system(size: size * 0.61, weight: .black))
                    .foregroundStyle(.black).rotationEffect(.degrees(-14))
            case Source.vk.rawValue:
                Color(rgb: 0x0077ff)
                Text("VK").font(.system(size: size * 0.43, weight: .heavy, design: .rounded))
                    .tracking(-1).foregroundStyle(.white)
            case Source.soundcloud.rawValue:
                LinearGradient(colors: [Color(rgb: 0xff8300), Color(rgb: 0xf34400)],
                               startPoint: .top, endPoint: .bottom)
                Image(systemName: "cloud.fill").font(.system(size: size * 0.48)).foregroundStyle(.white)
            case LinkedService.spotify.rawValue:
                Color.black
                Image("SpotifyLogo").renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(Color(rgb: 0x1ed760)).padding(size * 0.13)
            default:
                Color.white
                Image("GoogleLogo").resizable().scaledToFit().padding(size * 0.2)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct AccountsView: View {
    @EnvironmentObject private var player: Player
    @State private var profiles = [LinkedService: LinkedProfile]()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                heading("Воспроизведение и импорт")
                ForEach([Source.yandex, .vk, .soundcloud]) { source in
                    NavigationLink { SourceView(source: source) } label: {
                        card(source.rawValue, name: source.name, account: player.accounts[source],
                             description: source == .vk ? "Музыка и списки из файлов" : "Любимое и плейлисты")
                    }
                }
                heading("Связанные библиотеки").padding(.top, 8)
                ForEach(LinkedService.allCases) { service in
                    NavigationLink { LinkedAccountView(service: service) } label: {
                        card(service.rawValue, name: service.name, account: profiles[service]?.displayName,
                             description: service == .spotify ? "Треки и плейлисты" : "YouTube и YouTube Music")
                    }
                }
                Text("Выберите сервис для входа. Для локальных файлов аккаунт не нужен.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4).padding(.top, 4)
            }
            .padding(.horizontal, 16).padding(.bottom, 20)
        }
        .navigationTitle("Аккаунты")
        .buttonStyle(.plain)
        .onAppear {
            for service in LinkedService.allCases { profiles[service] = AccountIntegration.profile(service) }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 5).padding(.vertical, 3).accessibilityAddTraits(.isHeader)
    }

    private func card(_ id: String, name: String, account: String?, description: String) -> some View {
        HStack(spacing: 12) {
            ServiceIcon(name: id)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.headline)
                Text(account ?? description).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if account != nil {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Подключено")
            }
            Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .glass(20).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

struct SourceView: View {
    @EnvironmentObject private var player: Player
    let source: Source
    @State private var request: LoginRequest?
    @State private var lists = [RemoteList]()
    @State private var busy = false
    @State private var message = ""
    @State private var link = ""
    @State private var picker = false
    @State private var signingKey = ""
    @AppStorage("client.VKAudioClientID") private var vkID = ""
    @AppStorage("client.SoundCloudPublicClientID") private var scID = ""
    @State private var keyPresent = Keychain.read("yandex.signingKey") != nil
    @State private var operation: Task<Void, Never>?

    var body: some View {
        if source.referenceOnly {
            LinkedAccountView(service: source == .spotify ? .spotify : .google)
        } else {
            standardAccount
        }
    }

    private var standardAccount: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ServiceIcon(name: source.rawValue, size: 50)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.name).font(.headline)
                        Text(player.accounts[source] ?? "Аккаунт не подключён")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
                if player.accounts[source] != nil {
                    Button("Обновить профиль") { run { player.accounts[source] = try await player.catalog.account(source) } }
                    Button("Импортировать «Любимое»") { run {
                        let tracks = try await player.catalog.likes(source)
                        try Task.checkCancellation()
                        player.library.addLikes(tracks)
                        message = "В избранное добавлено записей — \(tracks.count)."
                    } }
                    Button("Показать плейлисты") { run {
                        lists = try await player.catalog.playlists(source)
                        if lists.isEmpty { message = "Нет доступных плейлистов." }
                    } }
                    if source == .yandex {
                        Button("Импортировать историю") { run {
                            let items = try await player.catalog.yandex.history()
                            player.library.recent = Array((items + player.library.recent).unique().prefix(500))
                            message = "Прочитано записей — \(items.count)."
                        } }
                    }
                    Button("Выйти", role: .destructive) { run { try await logout() } }
                } else {
                    Button { run {
                        let login = try await LoginRequest.begin(source, catalog: player.catalog)
                        try Task.checkCancellation()
                        request = login
                    } } label: {
                        Label("Войти через браузер", systemImage: "person.crop.circle.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }.buttonStyle(.borderedProminent)
                }
            }.disabled(busy)
            if busy {
                HStack { ProgressView(); Spacer(); Button("Отменить") { operation?.cancel() } }
            }
            if !message.isEmpty { Section { Text(message).font(.callout) } }
            if !lists.isEmpty {
                Section("Импортировать в медиатеку") {
                    ForEach(lists) { list in
                        Button(list.title) { run {
                            let tracks = try await player.catalog.tracks(list, from: source)
                            try save(tracks, as: list.title)
                        } }
                    }
                }.disabled(busy)
            }
            Section(source == .vk ? "Импорт списка" : "Импорт по ссылке") {
                if source == .vk {
                    TextEditor(text: $link).frame(minHeight: 85)
                    Button("Выбрать TXT, CSV или JSON") { picker = true }
                } else {
                    TextField("https://…", text: $link).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().keyboardType(.URL)
                }
                Button("Сохранить в медиатеку") { run { try await importText() } }
                    .disabled(link.trimmed.isEmpty)
            }.disabled(busy)
            instructions
        }
        .navigationTitle("Аккаунт")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { operation?.cancel() }
        .sheet(item: $request) { active in
            LoginSheet(request: active) { result in
                guard request?.id == active.id else { return }
                request = nil
                run { try await authorize(result.get()) }
            }
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.plainText, .commaSeparatedText, .json, .tabSeparatedText]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 4 * 1024 * 1024
                else { throw RXError.message("Размер файла превышает 4 МБ.") }
                link = try String(contentsOf: url, encoding: .utf8)
            } catch { message = error.localizedDescription }
        }
    }

    @ViewBuilder private var instructions: some View {
        switch source {
        case .yandex:
            Section {
                SecureField("Ключ клиента", text: $signingKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Сохранить в Связке ключей") {
                    do {
                        try Keychain.write(signingKey.trimmed, for: "yandex.signingKey")
                        keyPresent = true
                        signingKey = ""
                    } catch { message = error.localizedDescription }
                }.disabled(signingKey.trimmed.isEmpty)
                if keyPresent {
                    Button("Удалить ключ", role: .destructive) {
                        do { try Keychain.write(nil, for: "yandex.signingKey"); keyPresent = false }
                        catch { message = error.localizedDescription }
                    }
                }
            } header: { Text("Доступ к Lossless") } footer: {
                  Text("Ключ подписи разрешённого клиента нужен для FLAC и резервного запроса AAC или MP3 через get-file-info. Без ключа используется download-info. Доступные форматы зависят от прав аккаунта.")
              }
        case .vk:
            Section("Свой клиент ВК") {
                TextField("VK Audio Client ID", text: $vkID).keyboardType(.numberPad)
                    .disabled(player.accounts[source] != nil)
            }
            Text("Для доступа к музыке нужен клиент с правом audio. Строки «Исполнитель — Трек» можно импортировать без входа. Для потока требуется доступ ВК.")
        case .soundcloud:
            Section("Публичный каталог") {
                TextField("SoundCloud Public Client ID", text: $scID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Text("Публичный поиск и воспроизведение работают без сервера RX Playa. Идентификатор подбирается автоматически. Сервер нужен для входа в аккаунт.")
        case .local, .spotify, .youtube: EmptyView()
        }
    }

    @MainActor private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        operation = Task {
            defer { busy = false; operation = nil }
            do { try await action() }
            catch { message = Task.isCancelled || error is CancellationError ? "Отменено." : error.localizedDescription }
        }
    }

    private func authorize(_ token: String) async throws {
        if source == .soundcloud { try await player.catalog.soundcloud.complete(code: token) }
        else { try Keychain.write(token, for: source.rawValue) }
        do { player.accounts[source] = try await player.catalog.account(source) }
        catch { try await logout(); throw error }
    }
    private func logout() async throws {
        if source == .soundcloud { await player.catalog.soundcloud.logout() }
        else {
            try Keychain.write(nil, for: source.rawValue)
            if source == .yandex { await player.catalog.yandex.reset() }
        }
        player.accounts[source] = nil
        lists = []
    }
    private func save(_ items: [Track], as name: String) throws {
        try Task.checkCancellation()
        guard !items.isEmpty else { throw RXError.message("В источнике нет доступных композиций.") }
        player.library.lists.insert(Playlist(title: name, items: items), at: 0)
        message = "Сохранён плейлист «\(name)» · \(items.count)"
        link = ""
    }
    private func importText() async throws {
        switch source {
        case .yandex:
            guard let url = URL(string: link.trimmed) else { throw RXError.message("Проверьте ссылку.") }
            let (list, items) = try await player.catalog.yandex.playlist(url)
            try save(items, as: list.title)
        case .soundcloud:
            let items = try await player.catalog.soundcloud.importLink(link.trimmed)
            try save(items, as: source.name)
        case .vk: try save(VK.parseExport(link), as: source.name)
        case .local, .spotify, .youtube: break
        }
    }
}

@MainActor
private struct LinkedAccountView: View {
    let service: LinkedService
    @StateObject private var browser = OAuthBrowser()
    @State private var profile: LinkedProfile?
    @State private var clientID = ""
    @State private var message = ""
    @State private var busy = false
    @State private var operation: Task<Void, Never>?
    @EnvironmentObject private var player: Player
    @State private var playlistURL = ""
    @State private var showMusic = false
    @State private var showSettings = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    if let picture = profile?.picture {
                        AsyncImage(url: picture) { phase in
                            if let image = phase.image { image.resizable().scaledToFit() }
                            else { ServiceIcon(name: service.id, size: 50) }
                        }.frame(width: 50, height: 50).accessibilityHidden(true)
                    } else { ServiceIcon(name: service.id, size: 50) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile?.displayName ?? service.name).font(.headline)
                        Text(profile == nil ? "Аккаунт не подключён" : service.name + " · Подключено")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
                if profile == nil {
                    Button(action: login) {
                        Label("Войти через \(service.name)", systemImage: "person.crop.circle.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        run { profile = try await AccountIntegration.shared.refreshProfile(service) }
                    } label: { Label("Обновить профиль", systemImage: "arrow.clockwise") }
                }
            } footer: {
                Text(service == .google
                     ? "Google откроет системное окно входа. Для просмотра ваших видео и плейлистов нужен доступ на чтение YouTube."
                     : "Вход через Spotify даёт доступ на чтение вашего профиля, сохранённых треков и плейлистов.")
            }
            .disabled(busy)

            if busy {
                HStack {
                    ProgressView()
                    Text("Подождите…").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button("Отменить") { operation?.cancel() }
                }
            }
            if !message.isEmpty {
                Section { Text(message).font(.callout).accessibilityLabel(message) }
            }
            if profile != nil {
                Section(service.libraryName) {
                    NavigationLink {
                        LinkedLibraryView(service: service, collection: .likes, title: likesTitle)
                    } label: { Label(likesTitle, systemImage: "heart") }
                    NavigationLink {
                        LinkedLibraryView(service: service, collection: .playlists, title: "Плейлисты")
                    } label: { Label("Плейлисты", systemImage: "music.note.list") }
                }.disabled(busy)
            }
            if service == .spotify && profile != nil { spotifyLink }
            if service == .google {
                Section {
                    Button { showMusic = true } label: {
                        Label("Открыть YouTube Music", systemImage: "safari")
                    }
                } footer: {
                    Text("Веб-плеер использует отдельный сеанс Safari. Для личных подборок сайт может попросить войти ещё раз.")
                }
            }
            if profile == nil { clientSettings }
            else {
                Section {
                    Button("Выйти из аккаунта на iPhone", role: .destructive) {
                        run {
                            try await AccountIntegration.shared.logout(service)
                            profile = nil
                        }
                    }
                } footer: {
                    Text("RX Playa удалит сохранённый сеанс с этого устройства.")
                }.disabled(busy)
            }
        }
        .navigationTitle(service.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            profile = AccountIntegration.profile(service)
            if clientID.isEmpty { clientID = service.clientID }
            showSettings = clientID.isEmpty
        }
        .onDisappear { operation?.cancel() }
        .sheet(isPresented: $showMusic) {
            if let url = URL(string: "https://music.youtube.com/") {
                MusicSafariView(url: url).ignoresSafeArea()
            }
        }
    }

    private var spotifyLink: some View {
        Section {
            TextField("https://open.spotify.com/playlist/…", text: $playlistURL)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button {
                run {
                    let result = try await AccountIntegration.shared.spotifyPlaylist(playlistURL)
                    try Task.checkCancellation()
                    player.library.lists.insert(Playlist(title: result.title, items: result.tracks), at: 0)
                    message = "Сохранён плейлист «\(result.title)» · \(result.tracks.count)"
                    playlistURL = ""
                }
            } label: { Label("Импортировать по ссылке", systemImage: "link") }
                .disabled(playlistURL.trimmed.isEmpty)
        } header: {
            Text("Плейлист Spotify")
        } footer: {
            Text("Импортируются метаданные доступных треков. Spotify может ограничить импорт чужих списков.")
        }.disabled(busy)
    }

    private var likesTitle: String {
        service == .spotify ? "Любимые треки" : "Понравившиеся видео"
    }

    private var clientSettings: some View {
        Section {
            DisclosureGroup("Параметры входа", isExpanded: $showSettings) {
                TextField(service == .google ? "Google iOS Client ID" : "Spotify Client ID", text: $clientID,
                          axis: .vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.callout.monospaced())
                    .onChange(of: clientID) { _, value in
                        UserDefaults.standard.set(value.trimmed, forKey: "client." + service.setting)
                    }
                if let redirect = try? service.redirect(for: clientID.trimmed) {
                    Text("Адрес возврата").font(.caption).foregroundStyle(.secondary)
                    Text(redirect).font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let builtIn = SocialHTTP.config(service.setting), builtIn != clientID {
                    Button("Использовать ID сборки") { clientID = builtIn }
                }
            }
        } footer: {
            if showSettings {
                Text(service == .google
                     ? "В Google Cloud создайте клиент iOS для идентификатора \(Bundle.main.bundleIdentifier ?? "com.rentalx.playa.ios"). Включите YouTube Data API v3. Схема возврата задаётся при сборке."
                     : "Укажите публичный Client ID приложения Spotify. Зарегистрируйте rxplaya-spotify://callback в Spotify Dashboard. Секрет приложения не требуется.")
            }
        }.disabled(busy)
    }

    private func login() {
        run {
            let login = try NativeLogin(service, clientID: clientID)
            let callback = try await browser.open(login)
            try Task.checkCancellation()
            profile = try await AccountIntegration.shared.complete(login, callback: callback)
        }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        operation = Task {
            defer { busy = false; operation = nil }
            do { try await body() }
            catch is CancellationError {}
            catch {
                if !Task.isCancelled {
                    message = error.localizedDescription
                    if profile == nil { showSettings = true }
                }
            }
        }
    }
}

private struct MusicSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

private struct LinkedLibraryView: View {
    let service: LinkedService
    let collection: LinkedCollection
    let title: String
    var openURL: URL?
    @State private var rows = [LinkedEntry]()
    @State private var cursor: String?
    @State private var visited = Set<String>()
    @State private var loading = false
    @State private var message = ""
    @State private var revision = 0
    @EnvironmentObject private var player: Player
    @State private var transfer: Task<Void, Never>?
    @State private var transferMessage = ""
    @State private var saved = false

    var body: some View {
        List {
            if collection != .playlists {
                Section {
                    if transfer != nil {
                        HStack {
                            ProgressView()
                            Text("Загружаем треки…").font(.subheadline)
                            Spacer()
                            Button("Отменить") { transfer?.cancel() }
                        }
                    } else if !saved {
                        Button(action: saveCollection) {
                            Label(collection == .likes ? "Добавить в любимое" : "Импортировать плейлист",
                                  systemImage: "square.and.arrow.down")
                        }
                    }
                    if !transferMessage.isEmpty { Text(transferMessage).font(.callout) }
                } footer: {
                    Text("В медиатеке сохраняются названия, авторы и ссылки. При запуске RX Playa ищет запись в доступных каталогах. Подкасты и локальные файлы пропускаются.")
                }
            }
            Section {
                if let openURL {
                    Link(destination: openURL) {
                        Label("Открыть в \(service.libraryName)", systemImage: "arrow.up.right.square")
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, entry in
                    if collection == .playlists {
                        NavigationLink {
                            LinkedLibraryView(service: service, collection: .playlist(entry.key),
                                              title: entry.title, openURL: entry.link)
                        } label: { row(entry) }
                    } else if let track = entry.playback {
                        TrackRow(track: track) { player.play([track]) }
                    } else {
                        Link(destination: entry.link) {
                            HStack {
                                row(entry)
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    ServiceIcon(name: service.id, size: 24)
                    Text(service.libraryName).textCase(nil)
                }
            } footer: {
                if collection != .playlists {
                    Text("Нажмите на трек для запуска в RX Playa. Исходная ссылка есть в меню трека.")
                }
            }
            if loading { HStack { Spacer(); ProgressView(); Spacer() } }
            else if !message.isEmpty {
                Text(message).font(.callout)
                Button("Повторить") { revision += 1 }
            } else if cursor != nil {
                Button("Загрузить ещё") { revision += 1 }
            } else if rows.isEmpty {
                Text("Здесь пока нет записей.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .onDisappear { transfer?.cancel() }
        .task(id: revision) {
            if rows.isEmpty || cursor != nil { await load() }
        }
        .refreshable {
            guard !loading else { return }
            rows = []
            cursor = nil
            visited.removeAll()
            await load()
        }
    }

    @MainActor private func saveCollection() {
        guard transfer == nil, !saved else { return }
        transferMessage = ""
        transfer = Task {
            defer { transfer = nil }
            do {
                let items: [Track]
                if service == .spotify {
                    items = try await AccountIntegration.shared.spotifyTracks(collection)
                } else {
                    let entries = try await AccountIntegration.shared.entries(.google, collection: collection)
                    items = entries.compactMap(\.playback)
                }
                guard !items.isEmpty else { throw RXError.message("В списке нет доступных записей.") }
                try Task.checkCancellation()
                if collection == .likes {
                    player.library.addLikes(items)
                } else {
                    player.library.lists.insert(Playlist(title: title, items: items), at: 0)
                }
                saved = true
                transferMessage = "Импорт завершён · \(items.count)"
            } catch {
                if !Task.isCancelled { transferMessage = error.localizedDescription }
            }
        }
    }

    private func row(_ value: LinkedEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value.title).font(.body.weight(.medium)).foregroundStyle(.primary)
            if !value.subtitle.isEmpty {
                Text(value.subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }

    @MainActor private func load() async {
        guard !loading else { return }
        loading = true
        message = ""
        defer { loading = false }
        do {
            let page = try await AccountIntegration.shared.page(service, collection: collection, cursor: cursor)
            try Task.checkCancellation()
            rows.append(contentsOf: page.items)
            if let next = page.next, visited.insert(next).inserted { cursor = next }
            else { cursor = nil }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
