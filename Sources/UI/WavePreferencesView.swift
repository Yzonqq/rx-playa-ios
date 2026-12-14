import SwiftUI

/// Embedded by WaveSettings. Each selection is committed immediately.
struct WavePreferencesView: View {
    @EnvironmentObject private var player: Player
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Section {
            choice("Настроение", \.moodEnergy, WavePreferences.MoodEnergy.allCases,
                   title: \.title, icons: ["waveform", "sun.max", "bolt.fill", "leaf", "cloud.rain"])
            choice("Подборка", \.diversity, WavePreferences.Diversity.allCases,
                   title: \.title, icons: ["shuffle", "heart", "chart.line.uptrend.xyaxis", "sparkles"])
            choice("Язык", \.language, WavePreferences.Language.allCases,
                   title: \.title, icons: ["globe", "text.bubble", "character.book.closed", "pianokeys"])
        } header: {
            Text("Настроить волну")
        } footer: {
            if player.wavePreferences.language == .instrumental {
                Text("RX Playa ищет музыку без слов по данным и названиям треков. У некоторых записей нет такой отметки.")
            } else {
                Text("Выбор сохраняется на iPhone. Когда вы слушаете волну Яндекс Музыки, он применяется и к станции в вашем аккаунте.")
            }
        }

        Section {
            Toggle("Синхронизировать оценки", isOn: Binding(
                get: { player.wavePreferences.syncRatings },
                set: { update(\.syncRatings, $0) }
            ))
        } header: {
            Text("Яндекс Музыка")
        } footer: {
            Text("Лайки и дизлайки треков Яндекс Музыки, а также их отмена изменяют коллекцию в подключённом аккаунте. Во время волны Яндекс Музыка получает события воспроизведения и пропуска.")
        }
    }

    private func update<Value: Equatable>(_ path: WritableKeyPath<WavePreferences, Value>, _ value: Value) {
        var settings = player.wavePreferences
        guard settings[keyPath: path] != value else { return }
        settings[keyPath: path] = value
        player.updateWavePreferences(settings)
    }

    private func choice<Value: Hashable>(
        _ heading: String, _ path: WritableKeyPath<WavePreferences, Value>,
        _ options: [Value], title: KeyPath<Value, String>, icons: [String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(heading).font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 240 : 124), spacing: 8)], spacing: 7) {
                ForEach(options.indices, id: \.self) { i in
                    let option = options[i]
                    let active = player.wavePreferences[keyPath: path] == option
                    Button { update(path, option) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: active ? "checkmark.circle.fill" : icons[i])
                                .frame(width: 17)
                            Text(option[keyPath: title])
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(active ? Color.accentColor : Color.primary)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(active ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.09),
                                    in: RoundedRectangle(cornerRadius: 13))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option[keyPath: title])
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 4)
    }
}
