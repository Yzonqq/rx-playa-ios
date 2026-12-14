import Combine
import SwiftUI

/// The two surfaces share the same audio state. The animation clock runs only while visible.
private struct WaveField: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("waveMotion") private var moving = true
    @AppStorage("glassMode") private var mode: GlassMode = .auto
    @State private var power = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var heat = ProcessInfo.processInfo.thermalState
    @State private var visible = false
    var live: Bool
    var expanded: Bool

    private var animated: Bool {
        visible && phase == .active && moving && !reduced && !power &&
        heat != .serious && heat != .critical && mode != .off && mode != .lite
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / (live ? 30 : 20), paused: !animated)) { tick in
            let time = animated ? tick.date.timeIntervalSinceReferenceDate : 1.3
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size)
                let w = size.width, h = size.height
                let t = CGFloat(time)
                context.fill(Path(bounds), with: .linearGradient(Gradient(colors: [
                    Color(rgb: 0x40164f), Color(rgb: 0x231651), Color(rgb: 0x103e7b)
                ]), startPoint: .zero, endPoint: CGPoint(x: w, y: h)))

                func glow(_ color: Int, x: CGFloat, y: CGFloat, radius: CGFloat) {
                    let ramp = Gradient(colors: [Color(rgb: color).opacity(0.94), Color(rgb: color).opacity(0)])
                    context.fill(Path(bounds), with: .radialGradient(ramp,
                        center: CGPoint(x: x * w, y: y * h), startRadius: 0, endRadius: w * radius))
                }
                glow(0xd2498b, x: 0.07 + 0.13 * cos(t * 0.65), y: 0.35 + 0.3 * sin(t * 0.52), radius: 0.6)
                glow(0x6439d0, x: 0.46 + 0.18 * sin(t * 0.53), y: 0.56 + 0.28 * cos(t * 0.48), radius: 0.54)
                glow(0x1bbac8, x: 0.93 + 0.08 * sin(t * 0.62), y: 0.76 + 0.29 * sin(t * 0.39), radius: 0.46)

                if expanded {
                    let center = CGPoint(x: w * 0.5, y: h * 0.46)
                    let radius = min(w, h) * 0.28
                    for i in 0..<12 {
                        var ring = Path()
                        let fraction = CGFloat(i) / 11
                        for tick in 0...100 {
                            let angle = CGFloat(tick) * CGFloat.pi / 50
                            let pulse = sin(3 * angle + t * 0.73 + fraction * 3)
                            let shimmer = cos(5 * angle - t * 0.41 + fraction * 4)
                            let r = radius * (0.73 + 0.5 * fraction + pulse * 0.102 + shimmer * 0.067)
                            let point = CGPoint(x: center.x + r * cos(angle), y: center.y + r * sin(angle))
                            if tick == 0 { ring.move(to: point) } else { ring.addLine(to: point) }
                        }
                        context.stroke(ring, with: .color(.white.opacity(0.1 + Double(fraction) * 0.21)), lineWidth: 0.95)
                    }
                } else {
                    for i in 0..<3 {
                        var path = Path()
                        for n in 0...44 {
                            let x = CGFloat(n) / 44
                            let k = CGFloat(i)
                            let shift = sin(x * 7.1 + t * 0.62 + k * 0.32) * 0.19
                            let y = h * (0.57 + 0.065 * k + shift + cos(x * 12 - t * 0.48) * 0.06)
                            let point = CGPoint(x: w * x, y: y)
                            if n == 0 { path.move(to: point) } else { path.addLine(to: point) }
                        }
                        context.stroke(path, with: .color(.white.opacity(0.17)), lineWidth: 1.15)
                    }
                }
            }
        }
        .onAppear { visible = true }.onDisappear { visible = false }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            power = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            heat = ProcessInfo.processInfo.thermalState
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct WavePlay: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var audio: AudioEngine
    var size: CGFloat
    var body: some View {
        let running = player.wave && audio.isPlaying
        Button { player.playOrPauseWave() } label: {
            ZStack {
                Circle().fill(Color.white.opacity(0.19)).padding(-5)
                Circle().fill(.white)
                if player.startingWave { ProgressView().tint(.black) }
                else {
                    Image(systemName: running ? "pause.fill" : "play.fill")
                        .font(.system(size: size * 0.41, weight: .bold)).foregroundStyle(.black)
                        .offset(x: running ? 0 : size * 0.035)
                }
            }.frame(width: size, height: size).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.startingWave ? "Отменить запуск" : running ? "Пауза" : "Включить Мою волну")
        .accessibilityIdentifier("wave.play")
    }
}

struct WaveBanner: View {
    @EnvironmentObject private var player: Player
    let open: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 12) {
                    Image("RXGlyph").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 46, height: 48)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Моя волна").font(.title3.bold()).minimumScaleFactor(0.72).lineLimit(1)
                        Text(player.wave ? (player.startingWave ? "Подбираем треки…" : player.current?.title ?? "RX Wave") : "RX Wave")
                            .font(.subheadline.weight(.medium)).lineLimit(1).opacity(0.9)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 68).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHint("Открыть RX Wave")
            WavePlay(size: 44)
        }
        .foregroundStyle(.white).padding(.leading, 17).padding(.trailing, 20)
        .frame(minHeight: 92)
        .background { WaveField(live: player.wave, expanded: false).overlay(.black.opacity(0.15)) }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.19), lineWidth: 1).allowsHitTesting(false) }
        .accessibilityIdentifier("home.wave")
    }
}

struct WaveView: View {
    @EnvironmentObject private var player: Player
    let search: () -> Void
    let add: () -> Void
    @State private var seeds = [Track]()
    @State private var revision = 0
    private var active: Track? { player.wave && !player.startingWave ? player.current : nil }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ZStack {
                    WaveField(live: active != nil, expanded: true)
                    LinearGradient(colors: [.clear, .clear, .black.opacity(0.46)], startPoint: .top, endPoint: .bottom)
                    WavePlay(size: 72).offset(y: -12)
                    VStack(spacing: 3) {
                        Text("Моя волна").font(.title.bold()).lineLimit(1).minimumScaleFactor(0.7)
                        Text(player.startingWave ? "Подбираем треки…" : active == nil ? "Музыка по вашему вкусу" : "Персональное радио")
                            .font(.subheadline).lineLimit(1).minimumScaleFactor(0.75)
                    }.foregroundStyle(.white).padding(18).frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 282).clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))

                NavigationLink { WaveSettings() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "slider.horizontal.3")
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Настроить волну").font(.subheadline.weight(.semibold))
                            Text([player.wavePreferences.moodEnergy.title, player.wavePreferences.diversity.title,
                                  player.wavePreferences.language.title].joined(separator: " · "))
                                .font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        if player.rebuildingWave { ProgressView() }
                        else { Image(systemName: "chevron.right").font(.caption) }
                    }.multilineTextAlignment(.leading).padding(14).glass(20)
                }.buttonStyle(.plain)
                if let notice = player.waveNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                if let song = active {
                    HStack(spacing: 2) {
                        Button { player.showPlayer = true } label: {
                            HStack(spacing: 10) {
                                Art(track: song, size: 44, radius: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    ReadableLine(song.title).font(.headline)
                                    ReadableLine(song.artist).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        IconAction(title: "Больше не предлагать", icon: "hand.thumbsdown") { player.dislike(song) }
                        IconAction(title: "Любимое", icon: player.liked(song) ? "star.fill" : "star") { player.toggleLike(song) }
                            .foregroundStyle(player.liked(song) ? Color.accentColor : Color.primary)
                    }.padding(12).glass(22)
                    Button { player.stopWave() } label: {
                        Label("Остановить автоподбор", systemImage: "waveform.slash")
                            .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                    }
                } else if let current = player.current, !player.startingWave {
                    action("Продолжить очередь волной", icon: "waveform.badge.plus") { player.toggleWave() }
                    Text(current.artist + " · " + current.title).lineLimit(2).font(.subheadline).foregroundStyle(.secondary)
                }
                if player.library.files.isEmpty && player.accounts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        NavigationLink { AccountsView() } label: {
                            Label("Подключить музыку", systemImage: "person.crop.circle.badge.plus")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 48).glass(18)
                        }
                        action("Добавить из Файлов", icon: "folder", run: add)
                    }
                }
                action("Найти трек для волны", icon: "magnifyingglass", run: search)
                if active != nil {
                    upcoming
                } else {
                    if !seeds.isEmpty {
                        Text("Волна по треку").font(.title3.bold())
                        ForEach(seeds) { track in
                            TrackRow(track: track) { player.startWave(track) }
                        }
                    }
                }
            }.pagePadding()
        }
        .background(Color.rxGround)
        .onReceive(player.$library) { _ in revision &+= 1 }
        .task(id: revision) {
            let library = player.library
            let result = await Task.detached(priority: .utility) {
                WavePlan.candidates((library.favorites + library.recent + library.files).unique(),
                                    denied: library.disliked, queued: [], history: [], memory: 0, limit: 8)
            }.value
            if !Task.isCancelled { seeds = result }
        }
        .navigationTitle("RX Wave")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { WaveSettings() } label: {
                    Image(systemName: "slider.horizontal.3")
                }.accessibilityLabel("Настроить волну")
            }
        }
    }

    @ViewBuilder private var upcoming: some View {
        let queue = player.queue
        let indices = queue.indices.dropFirst(player.index + 1).prefix(6)
        if !indices.isEmpty {
            Text("Далее в эфире").font(.title3.bold())
            ForEach(indices, id: \.self) { position in
                TrackRow(track: queue[position]) {
                    guard player.queue.indices.contains(position),
                          player.queue[position].id == queue[position].id else { return }
                    player.jump(position)
                }
            }
        }
    }

    private func action(_ label: String, icon: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(label, systemImage: icon).font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48).glass(18)
        }
    }
}
