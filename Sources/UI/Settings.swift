import SwiftUI
import UIKit

/// A search result navigates to the setting itself when it has a dedicated page.
enum SettingsPage: String, CaseIterable, Identifiable {
    case integrations = "Аккаунт и интеграции"
    case appearance = "Внешний вид"
    case playback = "Воспроизведение"
    case downloads = "Загрузки"
    case performance = "Производительность"
    case system = "Система"
    case sources = "Источники и импорт"
    case together = "Слушать вместе"
    case stats = "Часто слушаю"
    case icons = "Значок приложения"
    case lyrics = "Тексты песен"
    case equalizer = "Эквалайзер"
    case wave = "RX Wave"
    case sleep = "Таймер сна"
    case files = "На iPhone"
    case glass = "Liquid Glass"
    case backup = "Копия настроек"

    var id: String { rawValue }
    static let categories: [Self] = [.integrations, .appearance, .playback, .downloads, .performance, .system]

    var details: (icon: String, subtitle: String, keywords: String) {
        switch self {
        case .integrations: ("person.crop.circle", "Профиль, сервисы и совместное прослушивание", "аккаунты вход ник имя")
        case .appearance: ("paintpalette", "Тема, цвет, значок и тексты песен", "светлая тёмная акцент палитра цвет оформление дизайн обложка")
        case .playback: ("speaker.wave.2", "Звук, эквалайзер, RX Wave и таймер", "скорость темп качество lossless flac аудио выход airplay тон")
        case .downloads: ("arrow.down.circle", "Локальные файлы, Wi-Fi и хранилище", "скачать wifi память кэш кеш импорт lossless flac mp3 wav")
        case .performance: ("speedometer", "Liquid Glass, анимация и экономия заряда", "батарея аккумулятор нагрев энергия предзагрузка волна")
        case .system: ("gearshape", "История, резервная копия и версия", "о приложении данные громкость статус конфиденциальность очистить")
        case .sources: ("square.stack.3d.up", "Яндекс Музыка, VK, SoundCloud, Spotify и Google", "любимое лайки плейлисты аккаунт вход авторизация вк yandex youtube спотифай гугл")
        case .together: ("person.2", "Создать комнату или войти по коду", "jam listen together синхронизация")
        case .stats: ("chart.bar", "Популярные треки из истории", "replay статистика прослушиваний")
        case .icons: ("app.dashed", "Современные, Стекло, Неон и Легаси", "иконка icon logo логотип значки приложения neon legacy glass pixel samsung")
        case .lyrics: ("text.quote", "Источники, перевод и отображение", "лирика lyrics язык строки слова lrclib")
        case .equalizer: ("slider.horizontal.3", "Пресеты и настройка десяти полос", "eq бас частоты усиление эквалайзер звук")
        case .wave: ("waveform", "Память, очередь и исключения", "радио повторы дизлайки волна заблокированные")
        case .sleep: ("moon", "Остановить музыку через заданное время", "минуты конец трека выключить")
        case .files: ("folder", "Управление сохранённой музыкой", "файлы удалить копию офлайн загрузки")
        case .glass: ("circle.lefthalf.filled", "Качество и интенсивность стекла", "авто full lite лёгкое выключить размытие стекло прозрачность")
        case .backup: ("externaldrive", "Экспорт и восстановление", "резервная копия данные импорт json")
        }
    }

    static func find(_ text: String) -> [Self] {
        let terms = text.split(whereSeparator: \.isWhitespace).map { String($0).folded }.filter { !$0.isEmpty }
        if terms.isEmpty { return categories }
        let matches = allCases.filter { page in
            let info = page.details
            let candidates = (page.rawValue + " " + info.subtitle + " " + info.keywords).folded
            return terms.allSatisfy { candidates.contains($0) }
        }
        let key = text.folded
        return matches.sorted { $0.rawValue.folded.contains(key) && !$1.rawValue.folded.contains(key) }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var player: Player
    @AppStorage("jam.nickname") private var nickname = ""
    @State private var linked = 0
    @State private var filter = ""
    @FocusState private var searching: Bool

    var body: some View {
        let pages = SettingsPage.find(filter)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Настройки").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                searchField
                if filter.trimmed.isEmpty {
                    NavigationLink { AccountsView().toolbar(.visible, for: .navigationBar) } label: {
                        HStack(spacing: 13) {
                            ProfileMark(name: nickname)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(nickname.trimmed.isEmpty ? "Аккаунты" : nickname)
                                    .font(.headline)
                                Text(player.accounts.isEmpty && linked == 0 ? "Подключить музыку" : "Подключено сервисов · \(player.accounts.count + linked)")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                        .padding(14).glass(22).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                if pages.isEmpty {
                    EmptyBlock(title: "Ничего не найдено", description: "Попробуйте «таймер», «цвет» или «звук».", icon: "magnifyingglass")
                } else {
                    VStack(spacing: 0) {
                        ForEach(pages) { page in
                            NavigationLink { SettingsDestination(page: page) } label: {
                                SettingsRow(page: page)
                            }.buttonStyle(.plain)
                            if page != pages.last { Divider().padding(.leading, 60) }
                        }
                    }
                    .background(Color.rxPanel, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
                if filter.trimmed.isEmpty {
                    Text("RX Playa · \(SettingsInfo.version)")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }
            .pagePadding()
        }
        .background(Color.rxGround)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .scrollDismissesKeyboard(.immediately)
        .onAppear { linked = LinkedService.allCases.filter { AccountIntegration.profile($0) != nil }.count }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Поиск по настройкам", text: $filter)
                .focused($searching).autocorrectionDisabled().submitLabel(.search)
                .onSubmit { searching = false }
            if !filter.isEmpty {
                Button {
                    filter = ""
                    searching = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }.accessibilityLabel("Очистить поиск")
            }
        }
        .padding(.leading, 14).frame(minHeight: 44)
        .background(Color.rxPanel, in: Capsule())
    }
}

private struct SettingsRow: View {
    let page: SettingsPage
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: page.details.icon)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 3) {
                Text(page.rawValue).font(.body.weight(.medium))
                Text(page.details.subtitle).font(.caption).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(minHeight: 60).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsDestination: View {
    let page: SettingsPage
    var body: some View {
        Group {
            switch page {
            case .integrations: ProfileSettings()
            case .appearance: AppearanceView()
            case .playback: AudioSettings()
            case .downloads: DownloadsSettings()
            case .performance: PerformanceSettings()
            case .system: SystemSettings()
            case .sources: AccountsView()
            case .together: PartyView()
            case .stats: ReplayView()
            case .icons: AppIconSettings()
            case .lyrics: LyricSettings()
            case .equalizer: EqualizerView()
            case .wave: WaveSettings()
            case .sleep: SleepSettings()
            case .files: TrackPage(title: page.rawValue, collection: .files)
            case .glass: GlassSettings()
            case .backup: SettingsBackupView()
            }
        }
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ProfileMark: View {
    let name: String
    var body: some View {
        ZStack {
            Circle().fill(Color.accentColor.opacity(0.13))
            if let initial = name.trimmed.first {
                Text(String(initial).uppercased()).font(.title2.bold())
            } else {
                Image(systemName: "person.fill").font(.title2)
            }
        }
        .foregroundStyle(Color.accentColor)
        .frame(width: 48, height: 48).accessibilityHidden(true)
    }
}

private struct ProfileSettings: View {
    @AppStorage("jam.nickname") private var nickname = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ProfileMark(name: nickname)
                    TextField("Имя профиля", text: $nickname)
                        .textContentType(.nickname).submitLabel(.done).font(.headline)
                }
            } footer: {
                Text("Имя хранится на iPhone. Участники увидят его при вашем входе в комнату.")
            }
            Section("Сервисы") {
                NavigationLink { AccountsView() } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Источники и импорт")
                            Text(SettingsPage.sources.details.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "square.stack.3d.up") }
                }
            }
            Section {
                NavigationLink { PartyView() } label: { Label("Слушать вместе", systemImage: "person.2") }
                NavigationLink { ReplayView() } label: {
                    Label("Часто слушаю", systemImage: "chart.bar")
                }
                NavigationLink { TrackPage(title: "История", collection: .recent) } label: {
                    Label("История прослушиваний", systemImage: "clock")
                }
            }
        }
        .navigationTitle("Аккаунт и интеграции").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}

struct AudioSettings: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var audio: AudioEngine
    @AppStorage("lossless") var lossless = true

    var body: some View {
        Form {
            Section {
                Toggle("Предпочитать Lossless", isOn: $lossless)
                    .onChange(of: lossless) { _, _ in player.prepareUpcoming() }
                if !player.streamingQuality.isEmpty { LabeledContent("Сейчас", value: player.streamingQuality) }
                if let resolved = player.resolvedTrack, let url = resolved.permalink {
                    Link("Открыть совпадение в " + resolved.source.name, destination: url)
                }
                HStack {
                    Label(audio.output.isEmpty ? "Аудиовыход" : audio.output, systemImage: "airplayaudio")
                    Spacer()
                    RouteButton().frame(width: 44, height: 44).accessibilityLabel("Выбрать аудиовыход")
                }
                NavigationLink { EqualizerView() } label: { Label("Эквалайзер", systemImage: "slider.horizontal.3") }
            } header: { Text("Качество и выход") } footer: {
                Text("Качество изменится при следующем запуске трека. Доступность FLAC зависит от сервиса.")
            }
            Section("Скорость") {
                LabeledContent("Темп", value: String(format: "%.2f×", audio.speed))
                Slider(value: $audio.speed, in: 0.5...2, step: 0.05).accessibilityLabel("Скорость")
                Toggle("Сохранять высоту тона", isOn: $audio.pitchCorrection)
                Button("Обычная скорость") { audio.speed = 1 }.disabled(audio.speed == 1)
            }
            Section {
                NavigationLink { WaveSettings() } label: { Label("RX Wave", systemImage: "waveform") }
                NavigationLink { SleepSettings() } label: {
                    HStack {
                        Label("Таймер сна", systemImage: "moon")
                        Spacer()
                        if let deadline = player.timerDeadline {
                            Text(deadline, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                        } else if player.sleepAfterTrack {
                            Text("До конца трека").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }.navigationTitle("Воспроизведение").navigationBarTitleDisplayMode(.inline)
    }
}

private struct SleepSettings: View {
    @EnvironmentObject private var player: Player
    @State private var custom = 30

    var body: some View {
        Form {
            if player.timerDeadline != nil || player.sleepAfterTrack {
                Section {
                    if let until = player.timerDeadline {
                        HStack { Text("Осталось"); Spacer(); Text(until, style: .timer).monospacedDigit() }
                    } else { Text("Воспроизведение остановится после трека") }
                    Button("Отключить", role: .destructive) { player.setSleep(minutes: nil) }
                }
            }
            Section("Быстрый выбор") {
                ForEach([15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) мин") { player.setSleep(minutes: minutes) }
                }
                Button("После текущего трека") { player.setSleep(minutes: nil, atEnd: true) }
                    .disabled(player.current == nil)
            }
            Section("Свой интервал") {
                Stepper("\(custom) мин", value: $custom, in: 5...720, step: 5)
                Button("Остановить через \(custom) мин") { player.setSleep(minutes: custom) }
            }
        }.navigationTitle("Таймер сна")
    }
}

struct WaveSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage("waveMemory") private var memory = 75
    @AppStorage("waveThreshold") private var threshold = 5
    var body: some View {
        Form {
            WavePreferencesView()
            Section {
                LabeledContent("Без повторов", value: memory > 0 ? "\(memory) треков" : "Выкл.")
                Slider(value: Binding(get: { Double(memory) }, set: { memory = Int($0) }), in: 0...500, step: 5)
                    .accessibilityLabel("Память волны")
                Stepper("Пополнение · \(threshold)", value: $threshold, in: 3...15)
            } footer: {
                Text("RX Wave готовит следующие три трека и пополняет очередь, когда число оставшихся треков достигает указанного порога. В маленькой медиатеке после всех вариантов могут снова прозвучать самые ранние записи.")
            }
            Section {
                NavigationLink { TrackPage(title: "Не включать", collection: .blocked) } label: {
                    Label("Исключённые треки · \(player.library.disliked.count)", systemImage: "hand.thumbsdown")
                }
                Button("По умолчанию") {
                    memory = 75; threshold = 5
                    player.updateWavePreferences(WavePreferences())
                }
            }
        }.navigationTitle("RX Wave")
    }
}

struct EqualizerView: View {
    @EnvironmentObject var audio: AudioEngine
    var body: some View {
        Form {
            Section {
                Toggle("Динамический режим", isOn: Binding(
                    get: { audio.tone != nil }, set: { audio.tone = $0 ? .init() : nil }
                ))
                if !audio.hasEqualizer {
                    Text("Настройки применяются к локальным и скачанным файлам при воспроизведении через AVAudioEngine.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if audio.tone != nil {
                Section("Характер звука") {
                    Stepper("Наклон · \(audio.tone?.tilt ?? 0)", value: Binding(
                        get: { audio.tone?.tilt ?? 0 }, set: { audio.tone?.tilt = $0 }), in: -5...5)
                    Stepper("Середина · \(audio.tone?.mid ?? 0)", value: Binding(
                        get: { audio.tone?.mid ?? 0 }, set: { audio.tone?.mid = $0 }), in: -5...5)
                    Toggle("Узкая полоса", isOn: Binding(
                        get: { audio.tone?.focused ?? false }, set: { audio.tone?.focused = $0 }))
                }
            } else {
                Section("Ручная настройка") {
                    Menu("Пресеты") {
                        ForEach(Equalizer.presets.indices, id: \.self) { i in
                            Button(Equalizer.presets[i].name) { audio.bands = Equalizer.presets[i].bands }
                        }
                    }
                    ForEach(Equalizer.frequencies.indices, id: \.self) { i in
                        VStack {
                            LabeledContent("\(Equalizer.frequencies[i]) Гц",
                                           value: String(format: "%+.1f дБ", audio.bands[i]))
                            Slider(value: $audio.bands[i], in: -12...12, step: 0.5)
                        }
                    }
                }
            }
            Button("Сбросить") { audio.tone = nil; audio.bands = Equalizer.presets[0].bands }
        }.navigationTitle("Эквалайзер").navigationBarTitleDisplayMode(.inline)
    }
}
