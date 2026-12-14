import SwiftUI
import UIKit

enum IconFamily: String, CaseIterable, Identifiable {
    case modern = "Современные", glass = "Стекло", neon = "Неон", legacy = "Легаси"
    var id: String { rawValue }
    var icons: [PlayaIcon] { PlayaIcon.all.filter { $0.family == self } }
}

/// Names match the asset catalogue and the Android AppIcon entries.
/// The primary AppIcon is selected by passing nil to UIKit.
struct PlayaIcon: Identifiable, Hashable {
    let id: String
    let label: String
    let family: IconFamily
    let accent: Int?
    var alternateName: String? { id == "Default" ? nil : id }
    var preview: String { "IconPreview" + id }

    init(_ id: String, _ label: String, _ family: IconFamily, _ accent: Int? = nil) {
        self.id = id
        self.label = label
        self.family = family
        self.accent = accent
    }

    static let primary = PlayaIcon("Default", "По умолчанию", .modern)
    static let all: [PlayaIcon] = [
        primary, .init("Monochrome", "Монохром", .modern),
        .init("LiquidGlass", "Liquid Glass", .glass, 0x6ea8ff),
        .init("LiquidGlassDark", "Liquid Glass Dark", .glass, 0x7c8cf8),
        .init("LiquidGlassClear", "Liquid Glass Clear", .glass, 0x55c2e6),
        .init("LiquidGlassClearDark", "Liquid Glass Clear Dark", .glass, 0x5aa9d6),
        .init("SamsungGlass", "Samsung Glass", .glass, 0x4c7dff),
        .init("SamsungGlassDark", "Samsung Glass Dark", .glass, 0x6c8eff),
        .init("SamsungGlassClear", "Samsung Glass Clear", .glass, 0x35b7c4),
        .init("SamsungGlassClearDark", "Samsung Glass Clear Dark", .glass, 0x2fa6b3),
        .init("PixelGlass", "Pixel Glass", .glass, 0x4285f4),
        .init("PixelGlassDark", "Pixel Glass Dark", .glass, 0x6091f7),
        .init("PixelGlassClear", "Pixel Glass Clear", .glass, 0x34a853),
        .init("PixelGlassClearDark", "Pixel Glass Clear Dark", .glass, 0x2e9e4c),
        .init("NeonSilver", "Neon Silver", .neon, 0xb9c2d0),
        .init("NeonCyan", "Neon Cyan", .neon, 0x22e3c8),
        .init("NeonViolet", "Neon Violet", .neon, 0xa46bff),
        .init("SamsungNeonSilver", "Samsung Neon Silver", .neon, 0xc4cbd8),
        .init("SamsungNeonCyan", "Samsung Neon Cyan", .neon, 0x19d3c5),
        .init("SamsungNeonViolet", "Samsung Neon Violet", .neon, 0x9a6cff),
        .init("PixelNeonSilver", "Pixel Neon Silver", .neon, 0xc7cdd6),
        .init("PixelNeonCyan", "Pixel Neon Cyan", .neon, 0x2bd9c6),
        .init("PixelNeonViolet", "Pixel Neon Violet", .neon, 0xb07cff),
        .init("LegacyClassic", "Старый значок", .legacy),
        .init("LegacyDark", "Старый, тёмный", .legacy),
        .init("LegacyAccent", "Старый в акценте", .legacy, 0x22e3c8)
    ]

    static func resolve(_ alternateName: String?) -> PlayaIcon {
        all.first { $0.alternateName == alternateName } ?? primary
    }

    func resolvedAccent(preset: Int, follows: Bool) -> Int {
        follows ? (accent ?? preset) : preset
    }
}

private struct AccentControls: DynamicProperty {
    init() {}

    @AppStorage("accent") var value = -1
    @AppStorage("accent.base") private var saved = -2
    @AppStorage("accent.followsIcon") var follows = true

    var color: Color { value < 0 ? .rxInk : Color(rgb: value) }
    var custom: Binding<Color> {
        Binding(get: { color }, set: { color in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return }
            func byte(_ value: CGFloat) -> Int { Int((min(1, max(value, 0)) * 255).rounded()) }
            select((byte(r) << 16) | (byte(g) << 8) | byte(b))
        })
    }

    func select(_ rgb: Int) {
        follows = false
        saved = rgb
        value = rgb
    }

    func update(_ icon: PlayaIcon, follow: Bool) {
        let base = saved == -2 ? value : saved
        saved = base
        follows = follow
        value = icon.resolvedAccent(preset: base, follows: follow)
    }
}

private struct IconPreview: View {
    let icon: PlayaIcon
    let size: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Image(icon.preview).resizable().scaledToFill().frame(width: size, height: size)
            .clipShape(shape).overlay { shape.strokeBorder(Color.primary.opacity(0.1)) }
            .accessibilityHidden(true)
    }
}

struct AppIconSettings: View {
    @State private var active = PlayaIcon.primary
    @State private var family = IconFamily.modern
    @State private var pending: String?
    @State private var failure: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var accent = AccentControls()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    IconPreview(icon: active, size: 66)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(active.label).font(.headline)
                        Text("На экране «Домой»").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.padding(16).glass(22)
                VStack(spacing: 7) {
                    Toggle("Цвета от значка", isOn: Binding(
                        get: { accent.follows },
                        set: { accent.update(active, follow: $0) }
                    ))
                    Text("Использовать акцент выбранного значка. Для одноцветных значков сохранится ваш цвет.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.horizontal, 4)
                if !UIApplication.shared.supportsAlternateIcons {
                    Label("На этом устройстве смена значка недоступна.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(IconFamily.allCases) { group in
                    VStack(spacing: 0) {
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { family = group }
                        } label: {
                            HStack(spacing: 12) {
                                if let sample = group.icons.first { IconPreview(icon: sample, size: 34) }
                                Text(group.rawValue).font(.headline)
                                Spacer()
                                Text("\(group.icons.count)").font(.subheadline).foregroundStyle(.secondary)
                                Image(systemName: group == family ? "chevron.down" : "chevron.right")
                                    .font(.caption.bold()).foregroundStyle(.secondary)
                            }.padding(14).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .accessibilityValue(group == family ? "Раскрыто" : "Свернуто")
                        if group == family {
                            Divider().padding(.horizontal, 12)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 8)], alignment: .leading, spacing: 18) {
                                ForEach(group.icons) { icon in tile(icon) }
                            }.padding(.vertical, 16).padding(.horizontal, 10)
                        }
                    }
                    .background(Color.rxPanel, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }.pagePadding()
        }
        .navigationTitle("Значок приложения").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let selected = PlayaIcon.resolve(UIApplication.shared.alternateIconName)
            active = selected
            family = selected.family
        }
        .alert("Не удалось сменить значок", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("Закрыть") { failure = nil } } message: { Text(failure ?? "") }
    }

    private func tile(_ icon: PlayaIcon) -> some View {
        let selected = active == icon
        return Button {
            change(to: icon)
        } label: {
            VStack(spacing: 9) {
                IconPreview(icon: icon, size: 62)
                    .overlay(alignment: .bottomTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3).symbolRenderingMode(.palette)
                                .foregroundStyle(Color.rxGround, Color.rxInk)
                                .background(Color.rxGround, in: Circle()).offset(x: 4, y: 4)
                        } else if pending == icon.id {
                            ProgressView().padding(4).background(.regularMaterial, in: Circle())
                        }
                    }
                Text(icon.label).font(.caption.weight(selected ? .bold : .regular))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(pending != nil || !UIApplication.shared.supportsAlternateIcons)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @MainActor private func change(to icon: PlayaIcon) {
        guard active != icon, pending == nil, UIApplication.shared.supportsAlternateIcons else { return }
        pending = icon.id
        UIApplication.shared.setAlternateIconName(icon.alternateName) { error in
            Task { @MainActor in
                pending = nil
                if let error { failure = error.localizedDescription; return }
                active = icon
                accent.update(icon, follow: accent.follows)
            }
        }
    }
}

struct AppearanceView: View {
    @EnvironmentObject private var player: Player
    @AppStorage("appearance") private var theme = 0
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @State private var icon = PlayaIcon.primary
    private var accent = AccentControls()
    private let colors = [-1, 0xd71921, 0x3d7bff, 0x18c07a, 0xffb020, 0xa066ff]
    private let names = ["Монохром", "Красный", "Лазурный", "Изумруд", "Янтарь", "Фиолетовый"]

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    if let current = player.current { Art(track: current, size: 46, radius: 11) }
                    else { IconPreview(icon: icon, size: 46) }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(player.current?.title ?? "RX Playa").font(.headline)
                        Text(player.current?.artist ?? "Так выглядит мини-плеер")
                            .font(.caption).foregroundStyle(.secondary)
                    }.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "heart.fill").foregroundStyle(accent.color)
                }
                .padding(12).glass(20)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                .accessibilityElement(children: .combine)
            }
            Section("Тема") {
                Picker("Оформление", selection: $theme) {
                    Text("Система").tag(0)
                    Text("Светлая").tag(1)
                    Text("Тёмная").tag(2)
                }.pickerStyle(.segmented)
                NavigationLink { GlassSettings() } label: {
                    LabeledContent("Liquid Glass", value: mode.rawValue)
                }
                NavigationLink { AppIconSettings() } label: {
                    HStack(spacing: 10) {
                        IconPreview(icon: icon, size: 32)
                        Text("Значок приложения")
                    }
                }
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 5) {
                    ForEach(colors.indices, id: \.self) { i in swatch(i) }
                }
                ColorPicker("Свой цвет", selection: accent.custom, supportsOpacity: false)
                Toggle("Цвета от значка", isOn: Binding(
                    get: { accent.follows }, set: { accent.update(icon, follow: $0) }
                ))
                Button("Сбросить цвет") { accent.select(-1) }
            } header: { Text("Акцент") } footer: {
                Text("При ручном выборе цвета привязка к значку отключится.")
            }
            Section {
                NavigationLink { LyricSettings() } label: { Label("Тексты песен", systemImage: "text.quote") }
            }
        }
        .navigationTitle("Внешний вид").navigationBarTitleDisplayMode(.inline)
        .onAppear { icon = PlayaIcon.resolve(UIApplication.shared.alternateIconName) }
    }

    private func swatch(_ index: Int) -> some View {
        let value = colors[index]
        let selected = value == accent.value && (!accent.follows || icon.accent == nil)
        let ink = value == -1 ? Color.rxInk : Color(rgb: value)
        return Button { accent.select(value) } label: {
            Circle().fill(ink)
                .overlay {
                    if selected {
                        Image(systemName: "checkmark").font(.caption.bold())
                            .foregroundStyle(value == -1 ? Color.rxGround : (index >= 3 ? Color.black : Color.white))
                    }
                }
                .frame(width: 33, height: 33)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityLabel(names[index]).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct LyricSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage("lyrics.translationLanguage") private var language = "ru"
    @AppStorage("lyrics.blur") private var blur = true
    @AppStorage("player.showLyricStrip") private var strip = true
    @AppStorage("prefetchLyrics") private var prefetch = true

    var body: some View {
        Form {
            Section {
                Toggle("Строка текста в плеере", isOn: $strip)
                Toggle("Приглушать неактивные строки", isOn: $blur)
            }
            Section {
                Toggle("Загружать текст заранее", isOn: $prefetch)
                Picker("Источник", selection: $player.lyricProvider) {
                    Text("Авто").tag(Optional<LyricProvider>.none)
                    ForEach(LyricProvider.allCases) { value in
                        Text(value.rawValue).tag(Optional(value))
                    }
                }
            } footer: {
                Text("В режиме «Авто» плеер проверяет несколько источников и выбирает текст с синхронизацией, если он доступен.")
            }
            Section {
                Picker("Язык перевода", selection: $language) {
                    ForEach(SettingsSnapshot.languages, id: \.self) { code in
                        Text((Locale(identifier: "ru").localizedString(forLanguageCode: code) ?? code).capitalized)
                            .tag(code)
                    }
                }
            } footer: {
                Text("Текст передаётся в Google только после нажатия кнопки перевода в плеере.")
            }
        }.navigationTitle("Тексты песен")
    }
}
