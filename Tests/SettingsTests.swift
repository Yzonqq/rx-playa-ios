import SwiftUI
import UIKit
import XCTest
@testable import RXPlaya

final class SettingsTests: XCTestCase {
    func testSixCategoriesAndSearchDestinations() {
        XCTAssertEqual(SettingsPage.find(" ").map(\.rawValue), [
            "Аккаунт и интеграции", "Внешний вид", "Воспроизведение",
            "Загрузки", "Производительность", "Система"
        ])
        XCTAssertEqual(SettingsPage.find("таймер сна").first, .sleep)
        XCTAssertEqual(SettingsPage.find("ВОЛНА дизлайки").first, .wave)
        XCTAssertEqual(SettingsPage.find("Google Spotify").first, .sources)
        XCTAssertEqual(SettingsPage.find("значок неон").first, .icons)
        XCTAssertEqual(SettingsPage.find("liquid lite").first, .glass)
        XCTAssertTrue(SettingsPage.find("звуковой телескоп").isEmpty)
    }

    func testAllIconsAndAccentPrecedence() {
        XCTAssertEqual(IconFamily.allCases.map { $0.icons.count }, [2, 12, 9, 3])
        XCTAssertEqual(Set(PlayaIcon.all.map(\.id)).count, 26)
        XCTAssertEqual(PlayaIcon.all.compactMap(\.accent).count, 22)
        XCTAssertEqual(PlayaIcon.all.compactMap(\.alternateName).count, 25)
        XCTAssertNil(PlayaIcon.primary.alternateName)
        XCTAssertEqual(PlayaIcon.resolve(nil), .primary)
        XCTAssertEqual(PlayaIcon.resolve("retired"), .primary)
        let icon = PlayaIcon.resolve("PixelNeonViolet")
        XCTAssertEqual(icon.resolvedAccent(preset: 0x18c07a, follows: true), 0xb07cff)
        XCTAssertEqual(icon.resolvedAccent(preset: 0x18c07a, follows: false), 0x18c07a)
        XCTAssertEqual(PlayaIcon.primary.resolvedAccent(preset: 123, follows: true), 123)
    }

    @MainActor func testEveryIconHasAnImageAsset() {
        for icon in PlayaIcon.all {
            XCTAssertNotNil(UIImage(named: icon.preview), icon.preview)
        }
    }

    func testBackupExcludesAccountsAndRecomputesAccentForCurrentIcon() throws {
        let suite = "RXPlayaTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("private-value", forKey: "jam.nickname")
        defaults.set("private-value", forKey: "client.SoundCloudPublicClientID")
        defaults.set(130, forKey: "waveMemory")
        defaults.set(0xd71921, forKey: "accent.base")
        defaults.set(true, forKey: "accent.followsIcon")
        defaults.set(false, forKey: "waveMotion")
        let data = try JSONEncoder().encode(SettingsSnapshot(defaults: defaults))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-value"))
        let restored = try JSONDecoder().decode(SettingsSnapshot.self, from: data)
        defaults.set(5, forKey: "waveMemory")
        try restored.apply(to: defaults, icon: .resolve("LegacyAccent"))
        XCTAssertEqual(defaults.integer(forKey: "waveMemory"), 130)
        XCTAssertEqual(defaults.integer(forKey: "accent"), 0x22e3c8)
        XCTAssertEqual(defaults.integer(forKey: "accent.base"), 0xd71921)
        XCTAssertFalse(defaults.bool(forKey: "waveMotion"))
        XCTAssertEqual(defaults.string(forKey: "jam.nickname"), "private-value")
    }

    func testOutOfRangeAndUnexpectedKeysRejectEntireBackup() throws {
        let suite = "RXPlayaTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var backup = SettingsSnapshot(defaults: defaults)
        backup.theme = 1
        backup.intensity = 4
        XCTAssertThrowsError(try backup.apply(to: defaults, icon: .primary))
        XCTAssertNil(defaults.object(forKey: "appearance"))
        backup.intensity = 1
        backup.flags["unrecognized"] = false
        XCTAssertThrowsError(try backup.apply(to: defaults, icon: .primary))
        XCTAssertNil(defaults.object(forKey: "unrecognized"))
    }
}
