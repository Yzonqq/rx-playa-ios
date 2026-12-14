import SwiftUI
import AVKit
import MediaPlayer

struct RouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .label
        picker.activeTintColor = .systemBlue
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct SystemVolume: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let slider = MPVolumeView(frame: .zero)
        slider.showsRouteButton = false
        slider.tintColor = .label
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

struct PlayerVolume: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill").accessibilityHidden(true)
            SystemVolume().frame(maxWidth: .infinity).frame(height: 44)
            Image(systemName: "speaker.wave.3.fill").accessibilityHidden(true)
        }
        .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
        .frame(height: 44)
    }
}

/// Keep the preview position independent of AVPlayer ticks while the thumb is down.
/// A cancelled gesture restores the current clock without making a network seek.
struct PlayerTimeline: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    @GestureState private var draft: CGFloat? = nil
    let track: Track

    var body: some View {
        let total = max(1, audio.duration > 0 ? audio.duration : track.duration)
        let fraction = draft ?? CGFloat(min(1, max(0, audio.elapsed / total)))
        let shown = Double(fraction) * total
        let enabled = !player.loading && (audio.duration > 0 || track.duration > 0)
        VStack(spacing: 0) {
            GeometryReader { geo in
                let travel = max(1, geo.size.width - 8)
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.17))
                    ForEach(audio.buffered, id: \.self) { range in
                        let start = CGFloat(min(1, max(0, range.lowerBound / total)))
                        let end = CGFloat(min(1, max(0, range.upperBound / total)))
                        Capsule().fill(.primary.opacity(0.24))
                            .frame(width: travel * max(0, end - start))
                            .offset(x: 4 + travel * start)
                    }
                    Capsule().fill(.primary.opacity(0.82))
                        .frame(width: 4 + travel * fraction)
                    Circle().fill(Color.rxInk)
                        .frame(width: 8, height: 8)
                        .scaleEffect(draft == nil ? 1 : 1.8)
                        .offset(x: travel * fraction)
                }
                .frame(height: draft == nil ? 5 : 8)
                .animation(.smooth(duration: 0.15), value: draft != nil)
                .frame(height: geo.size.height)
            }
            .frame(height: 26)
            HStack(spacing: 6) {
                Text(minutes(shown))
                Spacer(minLength: 0)
                if !player.streamingQuality.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                        Text(player.streamingQuality)
                    }
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.primary.opacity(0.10), in: Capsule())
                    .lineLimit(1).minimumScaleFactor(0.72)
                }
                Spacer(minLength: 0)
                Text("−" + minutes(total - shown))
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(draft == nil ? Color.secondary : Color.primary)
            .frame(minHeight: 20)
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .overlay {
            GeometryReader { geo in
                let length = max(1, geo.size.width - 8)
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($draft) { value, state, _ in
                            if enabled { state = min(1, max(0, (value.location.x - 4) / length)) }
                        }
                        .onEnded { value in
                            guard enabled else { return }
                            let part = min(1, max(0, (value.location.x - 4) / length))
                            commit(total * Double(part))
                        })
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Позиция в треке")
        .accessibilityIdentifier("player.timeline")
        .accessibilityValue("\(minutes(shown)) из \(minutes(total)), \(player.streamingQuality)")
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: commit(min(total, shown + 10))
            case .decrement: commit(max(0, shown - 10))
            @unknown default: break
            }
        }
    }

    private func commit(_ seconds: Double) {
        guard player.current?.id == track.id else { return }
        if player.streamingQuality.isEmpty {
            player.jump(player.index, start: seconds)
        } else {
            audio.seek(seconds)
        }
    }
}

struct PlayerTransport: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    var compact = false

    var body: some View {
        let loading = player.loading || audio.buffering
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            IconAction(title: "Назад", icon: "backward.fill", size: compact ? 29 : 32, action: player.previous)
            Spacer(minLength: 12)
            Button(action: player.toggle) {
                ZStack {
                    if loading {
                        ProgressView().tint(Color.rxInk).controlSize(.large)
                    } else {
                        Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 41 : 49, weight: .semibold))
                            .offset(x: audio.isPlaying ? 0 : 2)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 80, height: compact ? 58 : 70)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(loading ? "Остановить загрузку" : (audio.isPlaying ? "Пауза" : "Воспроизвести"))
            .accessibilityIdentifier("player.playPause")
            Spacer(minLength: 12)
            IconAction(title: "Дальше", icon: "forward.fill", size: compact ? 29 : 32) { player.next() }
            Spacer(minLength: 0)
        }
    }
}

struct PlayerFooter: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    let pane: PlayerPane
    let focus: Bool
    let select: (PlayerPane) -> Void
    let sound: () -> Void
    let party: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            tile(pane == .lyrics ? "Закрыть текст" : "Текст песни",
                 icon: "quote.bubble.fill", selected: pane == .lyrics) { select(.lyrics) }
                .accessibilityIdentifier("player.lyrics")
            Spacer(minLength: 2)
            HStack(spacing: 4) {
                if focus {
                    IconAction(title: "Назад", icon: "backward.fill", action: player.previous)
                    IconAction(title: audio.isPlaying ? "Пауза" : "Воспроизвести",
                               icon: audio.isPlaying ? "pause.fill" : "play.fill", action: player.toggle)
                    IconAction(title: "Дальше", icon: "forward.fill") { player.next() }
                } else if pane == .queue {
                    tile("Перемешать", icon: "shuffle", selected: player.shuffled, action: player.shuffle)
                    tile(repeatLabel, icon: player.mode == .one ? "repeat.1" : "repeat",
                         selected: player.mode != .off) { player.mode = player.mode.next }
                    tile("RX Wave", icon: "infinity", selected: player.wave, action: player.toggleWave)
                } else {
                    RouteButton().frame(width: 44, height: 44)
                        .accessibilityLabel("Выход звука")
                    Divider().frame(height: 17)
                    Button(action: sound) {
                        Group {
                            if audio.speed == 1 {
                                Image(systemName: player.timerDeadline != nil || player.sleepAfterTrack
                                      ? "moon.zzz.fill" : "slider.horizontal.3")
                            } else {
                                Text(String(format: "%.3g×", audio.speed)).font(.caption.bold())
                            }
                        }.frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Звук, скорость и таймер")
                    Divider().frame(height: 17)
                    IconAction(title: "Слушать вместе", icon: "person.2.fill", size: 18, action: party)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 2)
            .glass(25)
            Spacer(minLength: 2)
            tile(pane == .queue ? "Закрыть очередь" : "Очередь",
                 icon: "list.bullet", selected: pane == .queue) { select(.queue) }
                .accessibilityIdentifier("player.queue")
        }
        .frame(height: 52)
    }

    private var repeatLabel: String {
        switch player.mode {
        case .off: "Повтор выключен"
        case .all: "Повтор всей очереди"
        case .one: "Повтор трека"
        }
    }

    private func tile(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        IconAction(title: title, icon: icon, size: 21, action: action)
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .background {
                if selected { RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.14)) }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
