import SwiftUI

enum DockMetrics {
    static let gutter: CGFloat = 10
    static let height: CGFloat = 58
    static let inset: CGFloat = 4
    static let slotHeight = height - 2 * inset
    static func slotWidth(_ width: CGFloat) -> CGFloat {
        max(0, width - inset * 2) / CGFloat(MainTab.allCases.count)
    }

    static func selection(_ x: CGFloat, width: CGFloat) -> MainTab {
        let i = Int(max(0, x - inset) / max(1, slotWidth(width)))
        return MainTab.allCases[min(i, MainTab.allCases.count - 1)]
    }
}

struct FloatingTabs: View {
    @Binding var selection: MainTab
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var hover: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let slot = DockMetrics.slotWidth(width)
            let active = hover.map { DockMetrics.selection($0, width: width) } ?? selection
            let position = MainTab.allCases.firstIndex(of: active) ?? 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.accentColor.opacity(0.125))
                    .overlay { Capsule().strokeBorder(.primary.opacity(0.06), lineWidth: 0.6) }
                    .frame(width: slot, height: DockMetrics.slotHeight)
                    .scaleEffect(x: hover != nil && !reduced ? 1.07 : 1, y: hover != nil && !reduced ? 0.94 : 1)
                    .offset(x: CGFloat(position) * slot)
                    .allowsHitTesting(false)
                HStack(spacing: 0) {
                    ForEach(MainTab.allCases) { item in
                        Button {
                            selection = item
                        } label: {
                            Image(systemName: item.icon)
                                .font(.system(size: 22, weight: .semibold))
                                .scaleEffect(item == active && !reduced ? 1.08 : 1)
                                .foregroundStyle(item == active ? Color.accentColor : Color.secondary)
                                .frame(width: slot, height: DockMetrics.slotHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.rawValue)
                        .accessibilityIdentifier("tab." + item.icon)
                        .accessibilityAddTraits(item == selection ? .isSelected : [])
                    }
                }
            }
            .padding(DockMetrics.inset)
            .animation(reduced ? nil : .spring(response: 0.28, dampingFraction: 0.77), value: active)
            .simultaneousGesture(DragGesture(minimumDistance: 12)
                .updating($hover) { v, state, _ in
                    if abs(v.translation.width) > abs(v.translation.height) { state = v.location.x }
                }
                .onEnded { v in
                    guard abs(v.translation.width) > abs(v.translation.height) else { return }
                    selection = DockMetrics.selection(v.location.x, width: width)
                })
            .sensoryFeedback(.selection, trigger: selection)
        }
        .frame(height: DockMetrics.height)
        .glass(29)
        .accessibilityIdentifier("floating.tabs")
    }
}

struct MiniPlayer: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    @Environment(\.accessibilityReduceMotion) private var reduced
    @GestureState private var shift: CGSize = .zero
    let track: Track

    var body: some View {
        HStack(spacing: 0) {
            Button { player.showPlayer = true } label: {
                HStack(spacing: 10) {
                    Art(track: track, size: 40, radius: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        ReadableLine(track.title).font(.system(size: 15, weight: .semibold))
                        ReadableLine(track.artist).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Открыть плеер, \(track.title), \(track.artist)")
            .accessibilityIdentifier("mini.open")
            .offset(x: reduced ? 0 : shift.width * 0.2)
            .clipped()
            if player.loading || audio.buffering {
                Button(action: player.toggle) { ProgressView().frame(width: 44, height: 44) }
                    .accessibilityLabel("Приостановить")
            } else {
                IconAction(title: audio.isPlaying ? "Пауза" : "Играть",
                           icon: audio.isPlaying ? "pause.fill" : "play.fill",
                           size: 23, action: player.toggle)
            }
            IconAction(title: "Дальше", icon: "forward.fill", size: 23) { player.next() }
        }
        .padding(.leading, 13).padding(.trailing, 9)
        .frame(height: DockMetrics.height)
        .background(alignment: .bottomLeading) {
            GeometryReader { geo in
                let progress = min(1, max(0, audio.elapsed / max(1, audio.duration)))
                Capsule().fill(.primary.opacity(0.09))
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.accentColor).frame(width: geo.size.width * CGFloat(progress))
                    }
            }
            .frame(height: 1.5).padding(.horizontal, 22).padding(.bottom, 3)
        }
        .glass(24)
        .offset(y: reduced ? 0 : min(0, shift.height * 0.25))
        .simultaneousGesture(DragGesture(minimumDistance: 17)
            .updating($shift) { v, state, _ in state = v.translation }
            .onEnded { v in
                if abs(v.translation.width) > abs(v.translation.height) {
                    if v.translation.width < -60 { player.next() }
                    if v.translation.width > 60 { player.previous() }
                } else if v.predictedEndTranslation.height < -65 { player.showPlayer = true }
            })
        .accessibilityIdentifier("mini.player")
    }
}
