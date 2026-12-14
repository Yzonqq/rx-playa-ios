import Combine
import SwiftUI
import UIKit

enum PlayerPane { case cover, lyrics, queue }

struct NowPlaying: View {
    @EnvironmentObject private var player: Player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scene
    @AppStorage("player.hideStatusBar") private var hideStatus = false
    @AppStorage("player.showLyricStrip") private var showPreview = true
    @AppStorage("player.hideVolume") private var hideVolume = false
    @State private var pane: PlayerPane
    @State private var audioSettings = false
    @State private var stationSettings = false
    @State private var party = false
    @State private var focus = false
    @State private var closing = false
    @State private var originalIdleSetting: Bool?
    @GestureState(resetTransaction: Transaction(animation: .spring(response: 0.34, dampingFraction: 0.9)))
    private var drag = CGSize.zero

    init(initialPane: PlayerPane = .cover) {
        _pane = State(initialValue: initialPane)
    }

    var body: some View {
        GeometryReader { proxy in
            if let track = player.current {
                sheet(track, size: proxy.size, safe: proxy.safeAreaInsets)
            }
        }
        .presentationBackground(.clear)
        .statusBarHidden(hideStatus)
        .sheet(isPresented: $stationSettings) {
            NavigationStack { WaveSettings() }.presentationDetents([.large])
        }
        .sheet(isPresented: $audioSettings) {
            NavigationStack { AudioSettings() }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $party) { NavigationStack { PartyView() } }
        .sheet(item: $player.videoItem) { video in YouTubePlayback(video: video) }
        .sheet(item: $player.selectedForList) { track in ListPicker(track: track) }
        .modifier(PlaybackAlert(active: true))
        .accessibilityAction(.escape) {
            if pane == .cover { close() } else { select(.cover) }
        }
        .onChange(of: player.current?.id) { _, id in if id == nil { dismiss() } }
        .onChange(of: pane) { _, value in setScreenAwake(value == .lyrics && scene == .active) }
        .onChange(of: scene) { _, value in setScreenAwake(value == .active && pane == .lyrics) }
        .onDisappear { setScreenAwake(false) }
    }

    private func setScreenAwake(_ awake: Bool) {
        if awake {
            guard originalIdleSetting == nil else { return }
            originalIdleSetting = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let saved = originalIdleSetting {
            UIApplication.shared.isIdleTimerDisabled = saved
            originalIdleSetting = nil
        }
    }

    /// The content keeps its original proposal during an interactive dismissal.
    /// Only the clipping window moves towards the live 58 pt mini player.
    private func sheet(_ track: Track, size: CGSize, safe: EdgeInsets) -> some View {
        let dock = DockMetrics.height * 2 + 7 + 6
        let travel = max(1, size.height + safe.top - dock)
        let inset = max(DockMetrics.gutter, (size.width - 440) / 2)
        let progress = closing ? 1 : min(1, max(0, drag.height / travel))
        let height = size.height + safe.top + safe.bottom
        let fade = Double(min(1, max(0, (progress - 0.55) / 0.45)))
        let small = size.height < 670
        let compact = pane != .cover
        let gutter: CGFloat = size.width < 355 ? 16 : 24

        return VStack(spacing: small ? 3 : 6) {
            header(track)
                .reportPlayerFrame("header")
                .simultaneousGesture(pull(travel: travel))
            if !compact {
                Sleeve(track: track, shift: reduceMotion ? 0 : drag.width * 0.19)
                    .contentShape(Rectangle())
                    .gesture(pull(travel: travel, skip: true))
                    .accessibilityIdentifier("player.cover")
                    .transition(.opacity)
            }
            PlayerCredits(track: track, compact: compact, openCover: { select(.cover) })
                .reportPlayerFrame("credits")
                .simultaneousGesture(pull(travel: travel))
            switch pane {
            case .cover:
                if showPreview && !small {
                    LyricPreview(track: track) { select(.lyrics) }
                }
            case .lyrics:
                LyricsPane(track: track)
                    .id(track.id)
                    .frame(maxHeight: .infinity)
                    .reportPlayerFrame("lyrics")
                    .transition(.opacity)
            case .queue:
                QueuePane().frame(maxHeight: .infinity).reportPlayerFrame("queue").transition(.opacity)
            }
            if !focus {
                PlayerTimeline(track: track).id(track.id).reportPlayerFrame("timeline")
                PlayerTransport(compact: compact || small).reportPlayerFrame("transport")
                if !hideVolume && !compact && !small { PlayerVolume() }
            }
            PlayerFooter(pane: pane, focus: focus, select: select,
                         sound: { audioSettings = true }, party: { party = true })
                .reportPlayerFrame("footer")
        }
        .padding(.horizontal, gutter)
        .padding(.bottom, small ? 3 : 8)
        .frame(width: size.width, height: size.height)
        .padding(.top, safe.top).padding(.bottom, safe.bottom)
        .opacity(1 - Double(min(1, progress * 1.65)))
        .frame(width: max(1, size.width - progress * 2 * inset),
               height: max(1, height - (height - DockMetrics.height) * progress), alignment: .top)
        .background { SleeveBackdrop(track: track) }
        .clipShape(RoundedRectangle(cornerRadius: min(27, progress * 96), style: .continuous))
        .opacity(1 - fade)
        .offset(x: progress * inset, y: progress * travel - safe.top)
        .allowsHitTesting(!closing)
    }

    private func header(_ track: Track) -> some View {
        HStack(spacing: 0) {
            IconAction(title: "Свернуть плеер", icon: "chevron.down", size: 18, action: close)
                .accessibilityIdentifier("player.collapse")
            Spacer(minLength: 4)
            Button {
                if player.wave { stationSettings = true }
                else { player.startWave(track) }
            } label: {
                VStack(spacing: 6) {
                    Capsule().fill(.primary.opacity(0.50)).frame(width: 38, height: 5)
                    Label(player.wave ? "RX WAVE" : "Волна по треку", systemImage: player.wave ? "slider.horizontal.3" : "waveform")
                        .font(.caption.weight(.bold)).lineLimit(1).minimumScaleFactor(0.76)
                        .foregroundStyle(player.wave ? Color.accentColor : Color.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.wave ? "Настроить RX Wave" : "Включить волну по текущему треку")
            .accessibilityIdentifier("player.wave")
            Spacer(minLength: 4)
            if pane == .cover {
                Menu {
                    if let origin = player.resolvedTrack, let url = origin.permalink {
                        Link("Источник звука · " + origin.source.name, destination: url)
                    }
                    TrackActions(track: track)
                    Button { audioSettings = true } label: { Label("Звук и таймер", systemImage: "slider.horizontal.3") }
                } label: {
                    Image(systemName: "ellipsis").font(.title3.bold()).frame(width: 44, height: 44)
                }.accessibilityLabel("Действия с треком")
            } else {
                IconAction(title: focus ? "Показать управление" : "Развернуть на весь экран",
                           icon: focus ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           size: 17) {
                    withAnimation(animation) { focus.toggle() }
                }
            }
        }
        .frame(height: 44)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .contentShape(Rectangle())
    }

    private var animation: Animation? { reduceMotion ? nil : .snappy(duration: 0.32) }

    private func select(_ next: PlayerPane) {
        withAnimation(animation) {
            pane = next == pane ? .cover : next
            focus = false
        }
    }

    private func pull(travel: CGFloat, skip: Bool = false) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($drag) { value, state, transaction in
                transaction.animation = nil
                let delta = value.translation
                if skip, abs(delta.width) > abs(delta.height) {
                    state = CGSize(width: delta.width, height: 0)
                } else if delta.height > abs(delta.width) {
                    state = CGSize(width: 0, height: delta.height)
                } else { state = .zero }
            }
            .onEnded { value in
                let x = value.translation.width
                let y = value.translation.height
                if skip, abs(x) > 60, abs(x) > abs(y) * 1.25 {
                    if x < 0 { player.next() } else { player.previous() }
                    return
                }
                let predicted = value.predictedEndTranslation.height
                // A reversed flick should spring back, even well past the threshold.
                guard y > max(38, abs(x)), predicted > y - 64,
                      y > travel * 0.34 || predicted > travel * 0.50 else { return }
                close()
            }
    }

    private func close() {
        guard !closing else { return }
        if reduceMotion { dismiss(); return }
        withAnimation(.spring(duration: 0.36, bounce: 0), completionCriteria: .logicallyComplete) {
            closing = true
        } completion: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss() }
        }
    }
}

private struct Sleeve: View {
    @EnvironmentObject private var audio: AudioEngine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let track: Track
    let shift: CGFloat

    var body: some View {
        GeometryReader { available in
            let side = max(1, min(available.size.width, available.size.height - 14))
            Art(track: track, size: side, radius: 16)
                .id(track.id)
                .reportPlayerFrame("cover")
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.7)
                }
                .shadow(color: .black.opacity(0.24), radius: 15, y: 10)
                .scaleEffect(audio.isPlaying || reduceMotion ? 1 : 0.93)
                .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: audio.isPlaying)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: track.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(x: shift)
        }
    }
}

private struct PlayerCredits: View {
    @EnvironmentObject private var player: Player
    let track: Track
    let compact: Bool
    let openCover: () -> Void

    var body: some View {
        let liked = player.liked(track)
        let keys = track.signatures
        let disliked = player.library.disliked.contains { !$0.signatures.isDisjoint(with: keys) }
        HStack(spacing: 0) {
            if compact {
                Button(action: openCover) {
                    Art(track: track, size: 48, radius: 9)
                }.buttonStyle(.plain).accessibilityLabel("Вернуться к обложке").padding(.trailing, 10)
            }
            VStack(alignment: .leading, spacing: 3) {
                ReadableLine(track.title).font(compact ? .headline : .title2.bold())
                    .reportPlayerFrame("title")
                ReadableLine(track.artist).font(compact ? .subheadline : .body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .reportPlayerFrame("artist")
            }
            .padding(.trailing, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(track.title + ", " + track.artist)
            vote(disliked ? "Снять дизлайк" : "Не нравится", icon: "hand.thumbsdown",
                 selected: disliked, tint: .rxHeart) {
                if disliked { player.undoDislike(track) }
                else { player.dislike(track) }
            }.accessibilityIdentifier("player.dislike").reportPlayerFrame("dislike")
            vote(liked ? "Убрать из любимого" : "В любимое", icon: "star",
                 selected: liked, tint: .accentColor) { player.toggleLike(track) }
                .accessibilityIdentifier("player.like")
                .reportPlayerFrame("like")
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func vote(_ title: String, icon: String, selected: Bool, tint: Color,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: selected ? icon + ".fill" : icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(selected ? tint : Color.primary)
                .frame(width: 35, height: 35)
                .background(.primary.opacity(0.11), in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: selected)
    }
}

/// A low-resolution, stationary cover wash. Power Saver and Reduce Transparency
/// remove the second image and blur entirely.
private struct SleeveBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduce
    @Environment(\.colorScheme) private var scheme
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @AppStorage("intensity") private var intensity = 0.75
    @State private var power = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var heat = ProcessInfo.processInfo.thermalState
    let track: Track

    private var full: Bool {
        guard !reduce, intensity > 0 else { return false }
        if mode == .auto { return !power && heat != .serious && heat != .critical }
        return mode == .full
    }

    var body: some View {
        ZStack {
            Color.rxGround
            if full {
                Art(track: track, size: 180, radius: 0)
                    .id(track.id)
                    .blur(radius: 26, opaque: true)
                    .scaleEffect(5)
                    .saturation(1.25)
                    .opacity((scheme == .dark ? 0.70 : 0.52) * intensity)
            }
            LinearGradient(colors: [.clear, Color.rxGround.opacity(0.44)],
                           startPoint: .center, endPoint: .bottom)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            power = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            heat = ProcessInfo.processInfo.thermalState
        }
    }
}

#if DEBUG
/// Hosted layout tests consume real SwiftUI frames without depending on UIKit's
/// private representation of SwiftUI buttons or the current simulator model.
struct PlayerLayoutFrames: PreferenceKey {
    static let space = "RXPlaya.miniViewport"
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
#endif

extension View {
    @ViewBuilder func reportPlayerFrame(_ name: String) -> some View {
        #if DEBUG
        background {
            GeometryReader { bounds in
                Color.clear.preference(key: PlayerLayoutFrames.self, value: [
                    name: bounds.frame(in: .named(PlayerLayoutFrames.space))
                ])
            }
        }
        #else
        self
        #endif
    }
}
