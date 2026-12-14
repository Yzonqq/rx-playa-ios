import SwiftUI

private extension LyricsResult {
    func activeLine(at seconds: Double) -> Int? {
        guard timed else { return nil }
        return lines.lastIndex { ($0.time ?? .infinity) <= seconds }
    }
}

/// The sleeve and the full lyrics reader observe the same Player result.
/// Entering the reader does not blank, copy or refetch an existing lyric.
struct LyricPreview: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let track: Track
    let open: () -> Void

    private var caption: String {
        if let result = player.lyric {
            let time = audio.elapsed + (player.library.offsets[track.id] ?? 0)
            if let index = result.activeLine(at: time) { return result.lines[index].text }
            return result.lines.first?.text ?? "Открыть текст"
        }
        return player.lyricLoading ? "Ищем текст…" : "Текст песни"
    }

    var body: some View {
        let line = caption
        Button(action: open) {
            HStack(spacing: 7) {
                Image(systemName: "quote.opening").font(.caption2.weight(.bold))
                ReadableLine(line).font(.subheadline.weight(.semibold))
                    .id(line).transition(.opacity)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.secondary)
            .frame(height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: line)
        .accessibilityLabel("Открыть текст песни")
        .accessibilityValue(line)
    }
}

struct LyricsPane: View {
    @EnvironmentObject private var player: Player
    @AppStorage("lyrics.translationLanguage") private var preferredLanguage = "ru"
    @State private var translator = LyricTranslator()
    @State private var translation: LyricsResult?
    @State private var translating = false
    @State private var language: String?
    @State private var translationError: String?
    @State private var offsetOpen = false
    let track: Track

    private var selection: String { track.id + "|" + (player.lyricProvider?.id ?? "") }
    private var offset: Double { player.library.offsets[track.id] ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if let result = player.lyric, !result.lines.isEmpty {
                SyncedLines(result: result, translation: translation, offset: offset)
                    .id(result.provider)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.lyricLoading {
                ProgressView("Ищем текст…").frame(maxHeight: .infinity)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "text.quote").font(.title2)
                    Text("Текст не найден").font(.headline)
                    Button("Искать снова", action: player.reloadLyrics).buttonStyle(.bordered)
                        .frame(minHeight: 44)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: selection) {
            guard player.lyric == nil, !player.lyricLoading else { return }
            player.refreshLyrics(visible: true)
        }
        .onChange(of: selection) { _, _ in resetTranslation() }
        .onChange(of: player.lyric) { _, _ in resetTranslation() }
        .task(id: language) { await translate() }
        .sheet(isPresented: $offsetOpen) {
            LyricAdjustment(track: track).presentationDetents([.medium, .large])
        }
        .alert("Перевод", isPresented: Binding(
            get: { translationError != nil }, set: { if !$0 { translationError = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(translationError ?? "") }
    }

    private var availableLanguages: [String] {
        var choices = [preferredLanguage]
        for language in ["ru", "en"] where !choices.contains(language) { choices.append(language) }
        return choices
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Menu {
                Picker("Источник", selection: $player.lyricProvider) {
                    Text("Авто").tag(Optional<LyricProvider>.none)
                    ForEach(LyricProvider.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }
                Button(action: player.reloadLyrics) { Label("Обновить", systemImage: "arrow.clockwise") }
            } label: {
                HStack(spacing: 5) {
                    Text(player.lyric?.provider.rawValue ?? player.lyricProvider?.rawValue ?? "Авто")
                        .lineLimit(1).minimumScaleFactor(0.72)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Источник текста")
            Spacer(minLength: 0)
            if translating {
                Button(action: resetTranslation) { ProgressView().frame(width: 44, height: 44) }
                    .accessibilityLabel("Отменить перевод")
            } else {
                Menu {
                    Button("Оригинал", action: resetTranslation)
                    Section("Перевод через Google") {
                        ForEach(availableLanguages, id: \.self) { code in
                            Button(Locale(identifier: "ru").localizedString(forLanguageCode: code)?.capitalized ?? code) {
                                language = code
                            }
                        }
                    }
                } label: {
                    Image(systemName: "character.bubble")
                        .font(.system(size: 19, weight: .medium))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(translation == nil ? Color.primary : Color.accentColor)
                }.disabled(player.lyric == nil).accessibilityLabel("Перевод через Google")
            }
            Button { offsetOpen = true } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                    Text(String(format: "%+.2f с", offset)).monospacedDigit()
                }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.accessibilityLabel("Смещение текста").accessibilityValue(String(format: "%+.2f с", offset))
        }
        .font(.caption.weight(.semibold))
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .buttonStyle(.plain)
    }

    private func resetTranslation() {
        language = nil
        translation = nil
        translating = false
    }

    private func translate() async {
        guard let language, let original = player.lyric else { return }
        translating = true
        do {
            let result = try await translator.translate(original, to: language)
            guard !Task.isCancelled, player.lyric == original else { return }
            translation = result
            translating = false
        } catch {
            guard !Task.isCancelled else { return }
            resetTranslation()
            translationError = error.localizedDescription
        }
    }

}

private struct LyricAdjustment: View {
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss
    let track: Track

    private var binding: Binding<Double> {
        Binding(get: { player.library.offsets[track.id] ?? 0 }, set: {
            player.library.offsets[track.id] = min(30, max(-30, $0))
        })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Text(String(format: "%+.2f с", binding.wrappedValue))
                    .font(.largeTitle.monospacedDigit().weight(.medium))
                HStack(spacing: 12) {
                    IconAction(title: "Позже на 0,25 с", icon: "minus.circle") {
                        binding.wrappedValue -= 0.25
                    }
                    Slider(value: binding, in: -30...30, step: 0.25)
                        .accessibilityLabel("Смещение текста")
                    IconAction(title: "Раньше на 0,25 с", icon: "plus.circle") {
                        binding.wrappedValue += 0.25
                    }
                }
                Text("Плюс показывает строки раньше, минус — позже. Смещение сохраняется для этого трека.")
                    .multilineTextAlignment(.center).font(.footnote).foregroundStyle(.secondary)
                Button("Сбросить") { binding.wrappedValue = 0 }.frame(minHeight: 44)
            }.padding(.horizontal, 22)
                .navigationTitle("Синхронизация").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Готово") { dismiss() } }
        }
    }
}

private struct SyncedLines: View {
    @EnvironmentObject private var audio: AudioEngine
    @EnvironmentObject private var player: Player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("lyrics.blur") private var blur = true
    @GestureState private var dragging = false
    @State private var reading = false
    let result: LyricsResult
    let translation: LyricsResult?
    let offset: Double

    var body: some View {
        let active = result.activeLine(at: audio.elapsed + offset)
        let timed = result.timed
        GeometryReader { geo in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(result.lines.indices, id: \.self) { index in
                            line(index, active: active)
                                .id(index)
                        }
                    }
                    .padding(.top, timed ? geo.size.height * 0.36 : 20)
                    .padding(.bottom, timed ? geo.size.height * 0.58 : 20)
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("lyrics.scroll")
                .mask {
                    LinearGradient(colors: [.clear, .white, .white, .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .scaleEffect(x: 1, y: 1.33)
                }
                .simultaneousGesture(DragGesture(minimumDistance: 12).updating($dragging) { _, value, _ in
                    value = true
                })
                .onChange(of: dragging) { _, now in if timed && now { reading = true } }
                .task(id: dragging) {
                    guard reading && !dragging else { return }
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    reading = false
                }
                .onChange(of: active, initial: true) { previous, current in
                    guard !reading && !dragging && !voiceOver else { return }
                    scroll(reader, to: current, animated: previous != current)
                }
                .onChange(of: reading) { _, manual in
                    if !manual { scroll(reader, to: active) }
                }
                .onChange(of: translation) { _, _ in
                    if !reading && !voiceOver { scroll(reader, to: active) }
                }
                .onChange(of: geo.size.height) { _, _ in
                    if !reading && !voiceOver { scroll(reader, to: active, animated: false) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if reading && !dragging, active != nil {
                        Button { reading = false } label: {
                            Label("К текущей строке", systemImage: "waveform")
                                .font(.footnote.bold()).padding(.horizontal, 14)
                                .frame(minHeight: 44).glass(22)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func scroll(_ reader: ScrollViewProxy, to index: Int?, animated: Bool = true) {
        guard result.timed, !result.lines.isEmpty else { return }
        let target = index ?? 0
        withAnimation(reduceMotion || !animated ? nil : .smooth(duration: 0.44)) {
            reader.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.40))
        }
    }

    private func line(_ index: Int, active: Int?) -> some View {
        let row = result.lines[index]
        let activeTime = active.flatMap { result.lines[$0].time }
        let lit = activeTime != nil && row.time == activeTime
        let dim = !reading && !voiceOver && active != nil && !lit
        let text = VStack(alignment: .leading, spacing: 5) {
            Text(row.text)
                .font(.system(.title2, design: .rounded, weight: .bold))
            if let translation, translation.lines.indices.contains(index) {
                Text(translation.lines[index].text)
                    .font(.body.weight(.medium)).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .opacity(dim ? 0.48 : 1)
        .blur(radius: dim && blur && !reduceMotion ? 0.8 : 0)
        .scaleEffect(!reduceMotion && dim ? 0.96 : 1, anchor: .leading)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: dim)
        .contentShape(Rectangle())
        return Group {
            if let time = row.time, result.timed {
                Button {
                    reading = false
                    let target = max(0, time - offset)
                    if player.streamingQuality.isEmpty { player.jump(player.index, start: target) }
                    else { audio.seek(target) }
                } label: { text }
                    .buttonStyle(.plain)
                    .accessibilityHint("Перейти к \(minutes(time))")
                    .accessibilityAddTraits(lit ? .isSelected : [])
            } else { text }
        }
        .contextMenu { ShareLink(item: row.text) { Label("Поделиться строкой", systemImage: "square.and.arrow.up") } }
    }
}
