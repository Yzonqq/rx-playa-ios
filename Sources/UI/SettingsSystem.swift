import SwiftUI
import Combine
import UniformTypeIdentifiers
import UIKit

enum SettingsInfo {
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func storage(_ rows: [Track]) async -> Int64 {
        await Task.detached(priority: .utility) {
            var bytes: Int64 = 0
            var counted = Set<URL>()
            for item in rows {
                for url in [LocalFiles.audioURL(item), LocalFiles.coverURL(item)].compactMap({ $0 }) {
                    guard url.isFileURL, counted.insert(url).inserted else { continue }
                    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        bytes += Int64(size)
                    }
                }
            }
            return bytes
        }.value
    }
}

struct DownloadsSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage("downloadLossless") private var lossless = true
    @AppStorage("wifiDownloads") private var wifiOnly = false
    @AppStorage("cachePlayed") private var cachePlayed = true
    @State private var clearCopies = false
    @State private var bytes: Int64?
    @State private var networkBytes = 0
    @State private var clear = false
    @State private var pick = false
    @State private var progress: String?
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Toggle("Загружать только по Wi-Fi", isOn: $wifiOnly)
                Toggle("Предпочитать Lossless", isOn: $lossless)
            } header: { Text("Загрузка музыки") } footer: {
                Text("Файлы без потерь занимают больше места. Если сервис не предлагает FLAC, RX Playa выберет доступный формат.")
            }
            Section {
                Toggle("Сохранять при прослушивании", isOn: $cachePlayed)
                    .onChange(of: cachePlayed) { _, enabled in if !enabled { player.stopCaching() } }
                LabeledContent("Сохранено автоматически", value: String(player.library.automaticCopies?.count ?? 0))
                if let status = player.cacheNotice {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                Button("Удалить автоматические копии", role: .destructive) { clearCopies = true }
                    .disabled(player.library.automaticCopies?.isEmpty != false)
                    .confirmationDialog("Удалить автоматически сохранённую музыку?", isPresented: $clearCopies) {
                        Button("Удалить", role: .destructive) { player.clearAutomaticCopies() }
                        Button("Отмена", role: .cancel) {}
                    }
            } header: { Text("Автосохранение") } footer: {
                Text("Полные файлы в качестве воспроизведения сохраняются без ограничения числа записей. Расходуются трафик и место на iPhone. Потоки HLS, фрагменты и видео не копируются.")
            }
            Section {
                NavigationLink { TrackPage(title: "На iPhone", collection: .files) } label: {
                    LabeledContent("На iPhone", value: "\(player.library.files.count)")
                }
                Button { pick = true } label: {
                    Label("Добавить из «Файлов»", systemImage: "folder.badge.plus")
                }.disabled(progress != nil)
                if let progress { ProgressView(progress) }
                if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("Локальная музыка") } footer: {
                Text("Выбранные записи копируются в приложение. Оригиналы останутся в «Файлах».")
            }
            Section {
                LabeledContent("Музыка и обложки", value: bytes.map(SettingsInfo.size) ?? "Подсчёт…")
                LabeledContent("Сетевой кэш", value: SettingsInfo.size(Int64(networkBytes)))
                Button("Очистить сетевой кэш", role: .destructive) { clear = true }
                    .disabled(networkBytes == 0)
                    .confirmationDialog("Очистить сетевой кэш?", isPresented: $clear, titleVisibility: .visible) {
                        Button("Очистить", role: .destructive) {
                            URLCache.shared.removeAllCachedResponses()
                            Task { await CoverStore.shared.clear() }
                            refreshCache()
                        }
                        Button("Отмена", role: .cancel) {}
                    } message: { Text("Загруженная музыка и плейлисты сохранятся.") }
            } header: { Text("Хранилище") } footer: {
                Text("Удалить копию отдельного трека можно в разделе «На iPhone».")
            }
        }
        .navigationTitle("Загрузки").navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCache() }
        .task(id: player.library.files.count) {
            let value = await SettingsInfo.storage(player.library.files)
            if !Task.isCancelled { bytes = value }
        }
        .fileImporter(isPresented: $pick, allowedContentTypes: MusicImport.types,
                      allowsMultipleSelection: true) { result in
            Task { @MainActor in
                status = nil
                defer { progress = nil }
                do {
                    let urls = try result.get()
                    try await MusicImport.run(urls, into: player) { progress = $0 }
                    status = "Импорт завершён."
                } catch {
                    if (error as NSError).code != NSUserCancelledError { status = error.localizedDescription }
                }
            }
        }
    }

    private func refreshCache() {
        networkBytes = URLCache.shared.currentDiskUsage + URLCache.shared.currentMemoryUsage
    }
}

private extension GlassMode {
    var label: String {
        switch self {
        case .auto: "Авто"
        case .full: "Full"
        case .lite: "Lite"
        case .off: "Выключено"
        }
    }

    var description: String {
        switch self {
        case .auto: "Упрощает эффект при перегреве или экономии заряда."
        case .full: "Прозрачный материал и размытие фона."
        case .lite: "Лёгкая полупрозрачная подложка."
        case .off: "Однотонные панели без размытия."
        }
    }
}

struct GlassSettings: View {
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @AppStorage("intensity") private var intensity = 0.75
    @Environment(\.accessibilityReduceTransparency) private var reduce
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState

    private var effective: GlassMode {
        if reduce || intensity == 0 { return .off }
        if mode != .auto { return mode }
        return lowPower || thermal == .critical || thermal == .serious ? .lite : .full
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "waveform").font(.title2)
                    Text("RX Playa").font(.headline)
                    Spacer(minLength: 0)
                    Text(effective.label).font(.caption.bold())
                }
                .padding(16).glass(22)
                .padding(18)
                .background {
                    LinearGradient(colors: [Color(rgb: 0x6844e9), Color(rgb: 0xf45c9e), Color(rgb: 0xffae6c)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                .listRowInsets(EdgeInsets())
            }
            Section {
                ForEach(GlassMode.allCases, id: \.self) { candidate in
                    Button { mode = candidate } label: {
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(candidate.label).font(.body.weight(.medium))
                                Text(candidate.description).font(.footnote).foregroundStyle(.secondary)
                            }.fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Image(systemName: candidate == mode ? "checkmark.circle.fill" : "circle")
                                .font(.title3).foregroundStyle(candidate == mode ? Color.accentColor : Color.secondary)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(candidate == mode ? .isSelected : [])
                }
            } header: { Text("Качество эффекта") } footer: {
                if reduce {
                    Text("Системная настройка «Понижение прозрачности» отключила стекло.")
                } else if #available(iOS 26, *) {
                    Text("В полном режиме используется системное стекло iOS.")
                } else {
                    Text("На вашей версии iOS полный режим использует системное размытие.")
                }
            }
            Section {
                LabeledContent("Интенсивность", value: intensity.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: $intensity, in: 0...1, step: 0.05)
                    .accessibilityLabel("Интенсивность стекла")
            }.disabled(mode == .off || reduce)
        }
        .navigationTitle("Liquid Glass").navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
    }
}

struct PerformanceSettings: View {
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @AppStorage("waveMotion") private var motion = true
    @AppStorage("prefetchLyrics") private var prefetch = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Form {
            Section {
                NavigationLink { GlassSettings() } label: {
                    LabeledContent("Liquid Glass", value: mode.label)
                }
                Toggle("Живой градиент RX Wave", isOn: $motion)
            } header: { Text("Графика") } footer: {
                Text(reduceMotion
                     ? "В iOS включено уменьшение движения."
                     : "Статичный фон волны и лёгкий режим стекла помогают экономить заряд.")
            }
            Section {
                Toggle("Загружать тексты заранее", isOn: $prefetch)
                NavigationLink { LyricSettings() } label: { Label("Тексты песен", systemImage: "text.quote") }
            } header: { Text("Сеть") } footer: {
                Text("При смене трека старый поиск отменяется. Плеер отправляет до четырёх запросов одновременно.")
            }
            Section("Текущий режим iOS") { DeviceStatus() }
        }
        .navigationTitle("Производительность").navigationBarTitleDisplayMode(.inline)
    }
}

private struct DeviceStatus: View {
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var thermal = ProcessInfo.processInfo.thermalState
    var body: some View {
        Group {
            LabeledContent("Энергосбережение", value: lowPower ? "Вкл." : "Выкл.")
            LabeledContent("Нагрев", value: heat)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
    }

    private var heat: String {
        switch thermal {
        case .nominal: "Обычный"
        case .fair: "Умеренный"
        case .serious: "Высокий"
        case .critical: "Критический"
        @unknown default: "Недоступно"
        }
    }
}

struct SystemSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage("player.hideVolume") private var hideVolume = false
    @AppStorage("player.hideStatusBar") private var hideStatus = false
    @AppStorage("saveHistory") private var history = true
    @State private var clearListening = false
    @State private var clearSearch = false

    var body: some View {
        Form {
            Section("Плеер") {
                Toggle("Скрывать строку состояния", isOn: $hideStatus)
                Toggle("Скрывать громкость", isOn: $hideVolume)
            }
            Section {
                Toggle("Сохранять историю прослушиваний", isOn: $history)
                Button("Очистить историю поиска", role: .destructive) { clearSearch = true }
                    .disabled(player.library.queries.isEmpty)
                    .confirmationDialog("Удалить все поисковые запросы?", isPresented: $clearSearch, titleVisibility: .visible) {
                        Button("Удалить", role: .destructive) { player.library.queries = [] }
                        Button("Отмена", role: .cancel) {}
                    }
                Button("Очистить историю прослушиваний", role: .destructive) { clearListening = true }
                    .disabled(player.library.recent.isEmpty && player.library.plays.isEmpty)
                    .confirmationDialog("Удалить историю и счётчики прослушиваний?", isPresented: $clearListening, titleVisibility: .visible) {
                        Button("Удалить", role: .destructive) {
                            var copy = player.library
                            copy.recent.removeAll()
                            copy.plays.removeAll()
                            player.library = copy
                        }
                        Button("Отмена", role: .cancel) {}
                    }
            } header: { Text("История") } footer: {
                Text("История помогает RX Wave избегать повторов и формирует список «Часто слушаю».")
            }
            Section("Настройки") {
                NavigationLink { SettingsBackupView() } label: { Label("Копия настроек", systemImage: "externaldrive") }
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Button { UIApplication.shared.open(url) } label: { Label("Настройки iOS", systemImage: "gearshape") }
                }
            }
            Section("О приложении") {
                LabeledContent("RX Playa", value: "\(SettingsInfo.version) (\(SettingsInfo.build))")
                LabeledContent("iOS", value: UIDevice.current.systemVersion)
            }
        }
        .navigationTitle("Система").navigationBarTitleDisplayMode(.inline)
    }
}
