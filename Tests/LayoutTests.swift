#if DEBUG
import SwiftUI
import UIKit
import XCTest
@testable import RXPlaya

/// Run in an application-hosted simulator test. The simulator may be larger than
/// a 13 mini. One fixed-size child controller supplies the same viewport on each.
final class LayoutTests: XCTestCase {
    private static let screen = CGRect(x: 0, y: 0, width: 375, height: 812)
    private static let safe = CGRect(x: 0, y: 50, width: 375, height: 728)

    @MainActor
    func testFiveTabsAndLiveDock() async throws {
        let player = fixture()
        let names = ["home", "search", "library", "wave", "settings"]
        XCTAssertEqual(MainTab.allCases, [.home, .search, .library, .wave, .settings])
        for (tab, name) in zip(MainTab.allCases, names) {
            let frames = try await capture(RootView(initialTab: tab), name: name, player: player)
            let mini = try XCTUnwrap(frames["mini"], "Нет мини-плеера на вкладке \(tab.rawValue)")
            let tabs = try XCTUnwrap(frames["tabs"], "Нет переключателя вкладок \(tab.rawValue)")
            for row in [mini, tabs] {
                XCTAssertEqual(row.minX, 10, accuracy: 1, name)
                XCTAssertEqual(row.width, 355, accuracy: 1, name)
                XCTAssertEqual(row.height, 58, accuracy: 1, name)
            }
            XCTAssertEqual(tabs.minY - mini.maxY, 7, accuracy: 1, name)
            XCTAssertEqual(Self.safe.maxY - tabs.maxY, 6, accuracy: 1, name)
        }
    }

    @MainActor
    func testNowPlayingPanesWithLongCreditsAndSyncedLyrics() async throws {
        let player = fixture()
        let lyrics = try XCTUnwrap(player.lyric)
        let currentID = try XCTUnwrap(player.current?.id)
        let cases: [(PlayerPane, String)] = [(.cover, "cover"), (.lyrics, "lyrics"), (.queue, "queue")]
        for (pane, name) in cases {
            let frames = try await capture(
                NowPlaying(initialPane: pane), name: "player-\(name)", player: player, scheme: .dark
            )
            try checkPlayer(frames, pane: name)
            XCTAssertEqual(player.current?.id, currentID)
            XCTAssertEqual(player.lyric, lyrics, "Открытие экрана не должно сбрасывать готовый текст")
            XCTAssertFalse(player.lyricLoading)
        }
    }

    @MainActor
    func testCoverWithAccessibilityText() async throws {
        let frames = try await capture(NowPlaying(), name: "player-large-type",
                                       player: fixture(), textSize: .accessibility2)
        try checkPlayer(frames, pane: "cover")
    }

    @MainActor
    func testAccountsAppearanceAndFavorites() async throws {
        let player = fixture()
        try await capture(NavigationStack { AccountsView() }, name: "accounts", player: player)
        try await capture(NavigationStack { AppearanceView() }, name: "appearance", player: player)
        try await capture(NavigationStack { TrackPage(title: "Любимое", collection: .likes) },
                          name: "favorites", player: player, scheme: .dark)
    }

    @MainActor
    func testWelcomeLibraryAndSettingsPages() async throws {
        let player = fixture()
        try await capture(OnboardingView(finish: {}), name: "welcome", player: player)
        try await capture(NavigationStack { ReplayView() }, name: "replay", player: player)
        try await capture(NavigationStack { AppIconSettings() }, name: "icons", player: player)
        try await capture(NavigationStack { GlassSettings() }, name: "glass", player: player, scheme: .dark)
        try await capture(NavigationStack { AudioSettings() }, name: "audio", player: player)
        try await capture(NavigationStack { WaveSettings() }, name: "wave-settings", player: player, scheme: .dark)
        try await capture(NavigationStack { DownloadsSettings() }, name: "downloads", player: player)
        try await capture(NavigationStack { PerformanceSettings() }, name: "performance", player: player)
        try await capture(NavigationStack { SystemSettings() }, name: "system", player: player)
    }

    private func checkPlayer(_ frames: [String: CGRect], pane: String) throws {
        let middle = pane == "cover" ? ["cover", "credits"] : ["credits", pane]
        let sequence = ["header"] + middle + ["timeline", "transport", "footer"]
        let safe = Self.safe.insetBy(dx: -1, dy: -1)
        var previousEnd = Self.safe.minY
        for key in sequence {
            let frame = try XCTUnwrap(frames[key], "\(pane) / \(key)")
            XCTAssertTrue(safe.contains(frame), "\(pane) / \(key) за пределами Safe Area \(frame)")
            XCTAssertGreaterThanOrEqual(frame.minY, previousEnd - 1, "\(pane) / \(key) перекрыт")
            XCTAssertGreaterThanOrEqual(frame.height, 44 - 0.5, "\(pane) / \(key)")
            if key == pane {
                XCTAssertGreaterThan(frame.height, 210, pane)
                if pane == "cover" {
                    XCTAssertEqual(frame.width, frame.height, accuracy: 1)
                    XCTAssertEqual(frame.midX, Self.safe.midX, accuracy: 1)
                }
            }
            previousEnd = frame.maxY
        }
        let credits = try XCTUnwrap(frames["credits"])
        let title = try XCTUnwrap(frames["title"])
        let artist = try XCTUnwrap(frames["artist"])
        let like = try XCTUnwrap(frames["like"])
        let dislike = try XCTUnwrap(frames["dislike"])
        for line in [title, artist] {
            XCTAssertTrue(credits.insetBy(dx: -1, dy: -1).contains(line))
            XCTAssertGreaterThanOrEqual(line.width, 145)
            XCTAssertLessThanOrEqual(line.maxX, dislike.minX)
        }
        XCTAssertLessThanOrEqual(title.maxY, artist.minY)
        for button in [like, dislike] {
            XCTAssertTrue(credits.insetBy(dx: -1, dy: -1).contains(button))
            XCTAssertGreaterThanOrEqual(min(button.width, button.height), 44 - 0.5)
        }
        XCTAssertLessThanOrEqual(dislike.maxX, like.minX + 0.5)
    }

    @MainActor
    private func fixture() -> Player {
        let titles = [
            "Первый рейс", "Пока за окнами просыпаются города — расширенная концертная версия",
            "Линия света", "Стрелки", "Зимний сад", "Пять минут до лета", "Северный ветер", "Река"
        ]
        let artists = ["Электричка", "Камерный оркестр северного порта и приглашённые исполнители",
                       "Маяки", "Маяки", "Электричка", "Квартал", "Орбита", "Берег"]
        let tracks = titles.indices.map { index in
            Track(source: .local, key: "sample-\(index)", title: titles[index], artist: artists[index],
                  album: index < 4 ? "Белые ночи" : "Приливы", duration: Double(241 + index * 13))
        }
        var library = Library()
        library.files = tracks
        library.favorites = [tracks[1], tracks[3], tracks[5], tracks[0]]
        library.recent = [tracks[1], tracks[4], tracks[2], tracks[0]]
        library.plays = [tracks[1].id: 14, tracks[4].id: 8, tracks[2].id: 4]
        library.lists = [Playlist(title: "По дороге к морю", items: library.favorites, pinned: true),
                         Playlist(title: "Для длинных прогулок", items: tracks)]
        library.queries = ["Маяки", "Первый рейс"]
        library.lastQueue = tracks
        library.lastIndex = 1
        library.offsets[tracks[1].id] = 9
        let player = Player(preview: library)
        player.chart = tracks
        player.streamingQuality = "FLAC · 24 бит / 48 кГц"
        let lines = [
            "Гаснет свет на платформе", "И до самой реки", "По стеклу за вагоном", "Убегают огни",
            "Мимо тихих причалов", "Через спящие мосты", "Первым поездом к морю", "Едем я и ты"
        ]
        player.lyric = LyricsResult(lines: lines.enumerated().map { index, text in
            LyricLine(time: Double(index * 3), text: text)
        }, provider: .lrclib)
        return player
    }

    private final class FrameLog {
        var values: [String: CGRect] = [:]
    }

    @MainActor
    @discardableResult
    private func capture<Screen: View>(_ screen: Screen, name: String, player: Player,
                                      scheme: ColorScheme = .light,
                                      textSize: DynamicTypeSize = .large) async throws -> [String: CGRect] {
        let log = FrameLog()
        let size = Self.screen
        let safe = Self.safe
        let content = screen
            .environmentObject(player)
            .environmentObject(player.audio)
            .accentColor(.rxInk)
            .tint(Color.rxInk)
            .frame(width: safe.width, height: safe.height)
            .reportPlayerFrame("safe")
            .padding(.top, safe.minY)
            .padding(.bottom, size.maxY - safe.maxY)
            .frame(width: size.width, height: size.height)
            .background(Color.rxGround)
            .coordinateSpace(name: PlayerLayoutFrames.space)
            .onPreferenceChange(PlayerLayoutFrames.self) { log.values = $0 }
            .environment(\.locale, Locale(identifier: "ru_RU"))
            .environment(\.colorScheme, scheme)
            .dynamicTypeSize(textSize)

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: size)
        window.overrideUserInterfaceStyle = scheme == .light ? .light : .dark
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        root.addChild(host)
        host.view.frame = size
        host.view.autoresizingMask = []
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            window.isHidden = true
            window.rootViewController = nil
        }

        root.view.layoutIfNeeded()
        host.view.layoutIfNeeded()
        // Wait for a layout pass even when the simulator starts on a busy CI runner.
        for _ in 0..<40 {
            if log.values["safe"] != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Allow navigation containers and lyrics scroll position to settle.
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        let image = UIGraphicsImageRenderer(bounds: size, format: format).image { context in
            if !host.view.drawHierarchy(in: size, afterScreenUpdates: true) {
                host.view.layer.render(in: context.cgContext)
            }
        }
        let attachment = XCTAttachment(image: image, quality: .original)
        attachment.name = "375x812-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertEqual(host.view.bounds.size, size.size, name)
        XCTAssertEqual(image.size, size.size, name)
        let measured = try XCTUnwrap(log.values["safe"], name)
        XCTAssertEqual(measured.minY, safe.minY, accuracy: 1, name)
        XCTAssertEqual(measured.maxY, safe.maxY, accuracy: 1, name)
        XCTAssertEqual(measured.width, safe.width, accuracy: 1, name)
        try checkVisibleContent(image, name: name)
        return log.values
    }

    // Reject blank snapshots without binding CI to a particular iOS font rasterizer.
    private func checkVisibleContent(_ image: UIImage, name: String) throws {
        let source = try XCTUnwrap(image.cgImage, name)
        let gray = try XCTUnwrap(CGContext(data: nil, width: 64, height: 128, bitsPerComponent: 8,
                                          bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(source, in: CGRect(x: 0, y: 0, width: 64, height: 128))
        let data = try XCTUnwrap(gray.data)
        let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 64 * 128)
        let low = Int(samples.min() ?? 0)
        let high = Int(samples.max() ?? 0)
        withExtendedLifetime(gray) {
            XCTAssertGreaterThan(high - low, 12, "Снимок \(name) пуст")
        }
    }
}
#endif
