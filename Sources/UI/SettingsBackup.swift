import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Only portable preferences. Accounts, OAuth sessions, custom service settings,
/// display names and library contents never enter this file.
struct SettingsSnapshot: Codable, Equatable, Sendable {
    let schema: Int
    var theme: Int
    var preset: Int
    var glass: String
    var intensity: Double
    var memory: Int
    var threshold: Int
    var language: String
    var flags: [String: Bool]
    var station: WavePreferences?
    var cachePlayed: Bool?

    static let languages = ["ru", "en", "de", "fr", "es", "it", "zh", "ja", "tr"]

    static let switches = [
        "accent.followsIcon": true,
        "waveMotion": true, "prefetchLyrics": true, "lyrics.blur": true,
        "player.hideStatusBar": false, "player.hideVolume": false, "player.showLyricStrip": true,
        "downloadLossless": true, "wifiDownloads": false, "lossless": true, "saveHistory": true
    ]

    init(defaults: UserDefaults = .standard) {
        schema = 1
        station = WavePreferences.load(from: defaults)
        cachePlayed = defaults.object(forKey: "cachePlayed") as? Bool ?? true
        theme = defaults.integer(forKey: "appearance")
        let manual = defaults.object(forKey: "accent.base") as? Int ?? -2
        preset = manual >= -1 ? manual : (defaults.object(forKey: "accent") as? Int ?? -1)
        glass = defaults.string(forKey: "glassMode") ?? GlassMode.auto.rawValue
        intensity = defaults.object(forKey: "intensity") as? Double ?? 0.75
        memory = defaults.object(forKey: "waveMemory") as? Int ?? 75
        threshold = defaults.object(forKey: "waveThreshold") as? Int ?? 5
        language = defaults.string(forKey: "lyrics.translationLanguage") ?? "ru"
        flags = Dictionary(uniqueKeysWithValues: Self.switches.map { key, fallback in
            (key, defaults.object(forKey: key) as? Bool ?? fallback)
        })
    }

    var valid: Bool {
        schema == 1 && (0...2).contains(theme) && (-1...0xffffff).contains(preset)
            && GlassMode(rawValue: glass) != nil && (0.0...1.0).contains(intensity)
            && (0...500).contains(memory) && (1...15).contains(threshold)
            && Self.languages.contains(language)
            && Set(flags.keys) == Set(Self.switches.keys)
    }

    func apply(to defaults: UserDefaults = .standard, icon: PlayaIcon) throws {
        guard valid else { throw RXError.message("Файл настроек повреждён или создан другой версией приложения.") }
        defaults.set(theme, forKey: "appearance")
        defaults.set(preset, forKey: "accent.base")
        defaults.set(icon.resolvedAccent(preset: preset, follows: flags["accent.followsIcon"] == true), forKey: "accent")
        defaults.set(glass, forKey: "glassMode")
        defaults.set(intensity, forKey: "intensity")
        defaults.set(memory, forKey: "waveMemory")
        defaults.set(max(3, threshold), forKey: "waveThreshold")
        station?.save(to: defaults)
        if let cachePlayed { defaults.set(cachePlayed, forKey: "cachePlayed") }
        defaults.set(language, forKey: "lyrics.translationLanguage")
        for (key, enabled) in flags { defaults.set(enabled, forKey: key) }
    }
}

private struct SettingsFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let snapshot: SettingsSnapshot

    init(_ snapshot: SettingsSnapshot) { self.snapshot = snapshot }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= 64 * 1024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        snapshot = try JSONDecoder().decode(SettingsSnapshot.self, from: data)
        guard snapshot.valid else { throw CocoaError(.fileReadCorruptFile) }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return FileWrapper(regularFileWithContents: try encoder.encode(snapshot))
    }
}

struct SettingsBackupView: View {
    @EnvironmentObject private var player: Player
    @State private var document: SettingsFile?
    @State private var exporting = false
    @State private var importing = false
    @State private var pending: SettingsSnapshot?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                Button {
                    document = SettingsFile(SettingsSnapshot())
                    exporting = true
                } label: { Label("Сохранить в «Файлы»", systemImage: "square.and.arrow.up") }
                Button { importing = true } label: {
                    Label("Восстановить из файла", systemImage: "square.and.arrow.down")
                }
                .confirmationDialog("Применить настройки из файла?", isPresented: Binding(
                    get: { pending != nil }, set: { if !$0 { pending = nil } }
                ), titleVisibility: .visible, presenting: pending) { value in
                    Button("Восстановить") {
                        do {
                            try value.apply(icon: PlayaIcon.resolve(UIApplication.shared.alternateIconName))
                            if let prefs = value.station { player.updateWavePreferences(prefs) }
                            if value.cachePlayed == false { player.stopCaching() }
                            player.prepareUpcoming()
                            message = "Настройки восстановлены."
                        } catch { message = error.localizedDescription }
                    }
                    Button("Отмена", role: .cancel) {}
                } message: { _ in
                    Text("Текущие параметры оформления, качества, истории и RX Wave будут заменены.")
                }
            } footer: {
                Text("Копия включает тему, акцент, настройки стекла, плеера, текстов, RX Wave и загрузок. Музыка, история, плейлисты, данные входа и значок приложения останутся на этом устройстве.")
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .navigationTitle("Копия настроек")
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "RXPlaya-Settings") { result in
            switch result {
            case .success: message = "Копия настроек сохранена."
            case .failure(let error): message = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 65_537) ?? Data()
                guard data.count <= 65_536 else { throw CocoaError(.fileReadCorruptFile) }
                let value = try JSONDecoder().decode(SettingsSnapshot.self, from: data)
                guard value.valid else { throw CocoaError(.fileReadCorruptFile) }
                message = nil
                pending = value
            } catch {
                message = "Не удалось открыть копию настроек RX Playa. Проверьте файл JSON."
            }
        }
    }
}
