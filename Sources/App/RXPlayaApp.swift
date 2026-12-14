import Combine
import SwiftUI

@main
struct RXPlayaApp: App {
    @StateObject private var player = Player()
    @AppStorage("appearance") private var theme = 0
    @AppStorage("accent") private var accent = -1
    @AppStorage("welcome.complete") private var welcomed = false
    private let existingLibrary = FileManager.default.fileExists(atPath: Library.url.path)

    @ViewBuilder private var start: some View {
        if welcomed || existingLibrary ||
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            RootView().onAppear { welcomed = true }
        } else {
            OnboardingView { welcomed = true }
        }
    }

    var body: some Scene {
        WindowGroup {
            start
                .environmentObject(player)
                .environmentObject(player.audio)
                .accentColor(accent < 0 ? Color.rxInk : Color(rgb: accent))
                .tint(accent < 0 ? Color.rxInk : Color(rgb: accent))
                .preferredColorScheme(theme == 1 ? .light : (theme == 2 ? .dark : nil))
        }
    }
}

enum MainTab: String, CaseIterable, Identifiable {
    case home = "Главная", search = "Поиск", library = "Медиатека", wave = "RX Wave", settings = "Настройки"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: "house.fill"
        case .search: "magnifyingglass"
        case .library: "square.stack.fill"
        case .wave: "waveform"
        case .settings: "gearshape.fill"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var player: Player
    @State private var tab: MainTab
    @State private var files = false
    @State private var typing = false
    @State private var importState: String?
    @State private var search = ""

    init(initialTab: MainTab = .home) {
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        TabView(selection: $tab) {
            ForEach(MainTab.allCases) { item in
                NavigationStack {
                    content(item)
                        .toolbar(.hidden, for: .tabBar)
                }
                .toolbar(.hidden, for: .tabBar)
                .tag(item)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !typing {
                VStack(spacing: 7) {
                    if let importState {
                        Text(importState).font(.caption).padding(10).glass()
                    }
                    if let track = player.current {
                        MiniPlayer(track: track)
                            .reportPlayerFrame("mini")
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    FloatingTabs(selection: $tab).reportPlayerFrame("tabs")
                }
                .frame(maxWidth: 440).padding(.horizontal, DockMetrics.gutter)
                .padding(.vertical, 6)
                .background(alignment: .bottom) {
                    LinearGradient(colors: [.clear, Color.rxGround.opacity(0.7)],
                                   startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: .bottom).allowsHitTesting(false)
                }
                .animation(.snappy(duration: 0.26), value: player.current != nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            typing = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            typing = false
        }
        .background(Color.rxGround.ignoresSafeArea())

        .fileImporter(isPresented: $files, allowedContentTypes: MusicImport.types,
                      allowsMultipleSelection: true) { result in
            Task {
                do {
                    let urls = try result.get()
                    try await MusicImport.run(urls, into: player) { importState = $0 }
                } catch { player.message = error.localizedDescription }
                importState = nil
            }
        }
        .fullScreenCover(isPresented: $player.showPlayer) { NowPlaying() }
        .sheet(item: Binding(get: { player.showPlayer ? nil : player.videoItem },
                             set: { if !player.showPlayer { player.videoItem = $0 } })) { video in
            YouTubePlayback(video: video)
        }
        .sheet(item: Binding(get: { player.showPlayer ? nil : player.selectedForList },
                             set: { if !player.showPlayer { player.selectedForList = $0 } })) { track in
            ListPicker(track: track)
        }
        .modifier(PlaybackAlert(active: !player.showPlayer))
    }

    @ViewBuilder func content(_ item: MainTab) -> some View {
        switch item {
        case .home:
            HomeView(add: { files = true }, search: { tab = .search }, wave: { tab = .wave })
        case .search: SearchView(query: $search)
        case .library: LibraryView(add: { files = true })
        case .wave: WaveView(search: { tab = .search }, add: { files = true })
        case .settings: SettingsView()
        }
    }
}

struct PlaybackAlert: ViewModifier {
    @EnvironmentObject var player: Player
    var active: Bool
    func body(content: Content) -> some View {
        content.alert("RX Playa", isPresented: Binding(
            get: { active && player.message != nil },
            set: { if !$0 && active { player.message = nil } }
        )) {
            Button("Закрыть") { player.message = nil }
        } message: { Text(player.message ?? "") }
    }
}
