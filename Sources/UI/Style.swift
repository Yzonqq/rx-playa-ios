import Combine
import SwiftUI
import UIKit

extension Color {
    init(rgb: Int) {
        self.init(.sRGB, red: Double(rgb >> 16 & 255) / 255,
                  green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }
    static let rxPanel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(Color(rgb: 0x141416)) : UIColor(Color(rgb: 0xf2f2f7))
    })
    static let rxGround = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .white })
    static let rxInk = Color(uiColor: .label)
    static let rxHeart = Color(rgb: 0xfa2d48)
}

enum GlassMode: String, CaseIterable {
    case auto = "Авто", full = "Полное", lite = "Лёгкое", off = "Выкл."
}

struct GlassPanel: ViewModifier {
    @AppStorage("glassMode") var mode: GlassMode = .auto
    @AppStorage("intensity") var intensity = 0.75
    @Environment(\.accessibilityReduceTransparency) private var reduce
    @State private var power = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var heat = ProcessInfo.processInfo.thermalState
    let radius: CGFloat
    var style: GlassMode {
        if reduce || intensity <= 0 { return .off }
        if mode != .auto { return mode }
        return power || heat == .serious || heat == .critical ? .lite : .full
    }

    @ViewBuilder private func surface(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        switch style {
        case .off:
            content.background(Color.rxPanel, in: shape)
        case .lite:
            content.background(Color.rxPanel.opacity(1 - intensity * 0.14), in: shape)
        case .auto, .full:
            #if compiler(>=6.2)
            if #available(iOS 26, *) {
                content.glassEffect(.regular.tint(Color.rxPanel.opacity((1 - intensity) * 0.85)), in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
                    .background(Color.rxPanel.opacity(1 - intensity), in: shape)
            }
            #else
            content.background(.regularMaterial, in: shape)
                .background(Color.rxPanel.opacity(1 - intensity), in: shape)
            #endif
        }
    }

    private var rim: LinearGradient {
        let strength = intensity * (style == .full ? 1.0 : 0.54)
        return LinearGradient(colors: [
            .white.opacity(strength * 0.7), .primary.opacity(strength * 0.09),
            .white.opacity(strength * 0.21), .black.opacity(strength * 0.08),
            .white.opacity(strength * 0.41)
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return surface(content)
            .overlay {
                if style != .off {
                    shape.strokeBorder(rim, lineWidth: 0.85)
                        .allowsHitTesting(false)
                }
                if style == .full {
                    shape.fill(LinearGradient(colors: [
                        .white.opacity(0.13 * intensity), .clear, .clear, .white.opacity(0.04 * intensity)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .allowsHitTesting(false)
                }
            }
            .shadow(color: .black.opacity(style == .full ? 0.105 : 0), radius: 11, y: 4)

            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                power = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                heat = ProcessInfo.processInfo.thermalState
            }
    }
}

extension View {
    func glass(_ radius: CGFloat = 24) -> some View { modifier(GlassPanel(radius: radius)) }
    func pagePadding() -> some View {
        padding(.horizontal, 16).padding(.bottom, 16).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Measure the uncompressed text without letting its ideal width expand its parent.
struct ReadableLine: View {
    let value: String
    init(_ value: String) { self.value = value }
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @State private var power = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var textWidth: CGFloat = 0
    @State private var start = Date()

    var body: some View {
        Text(value.isEmpty ? " " : value)
            .lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay {
                GeometryReader { frame in
                    let overflow = max(0, textWidth - frame.size.width)
                    if overflow > 1 && (reduced || power) {
                        ScrollView(.horizontal) { measuredText }.scrollIndicators(.hidden)
                    } else if overflow > 1 && phase == .active {
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                            let x = Self.displacement(tick.date.timeIntervalSince(start), overflow: overflow)
                            measuredText.offset(x: -x)
                                .frame(width: frame.size.width, alignment: .leading)
                        }
                    } else {
                        measuredText
                    }
                }
                .clipped()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(value)
            .onChange(of: value) { _, _ in start = Date() }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                power = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
    }

    private var measuredText: some View {
        Text(value).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if textWidth != width { textWidth = width; start = Date() }
            }
    }

    nonisolated static func displacement(_ seconds: TimeInterval, overflow: CGFloat) -> CGFloat {
        guard overflow > 0 else { return 0 }
        let duration = max(1.2, Double(overflow) / 28)
        let t = max(0, seconds).truncatingRemainder(dividingBy: duration * 2 + 3.2)
        let elapsed = t < duration + 1.6 ? t - 1.6 : duration * 2 + 3.2 - t
        return overflow * CGFloat(min(1, max(0, elapsed / duration)))
    }
}

struct Art: View {
    var track: Track?
    var size: CGFloat
    var radius: CGFloat = 8
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var loadedURL: URL?
    @State private var image: UIImage?
    private var url: URL? { track.flatMap(LocalFiles.coverURL) }
    private var placeholder: some View {
        let hue = Double((track?.title.utf8.reduce(0) { ($0 + Int($1)) % 360 } ?? 245)) / 360
        return LinearGradient(colors: [Color(hue: hue, saturation: 0.52, brightness: 0.68),
                                       Color(hue: hue, saturation: 0.65, brightness: 0.19)],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay { Image("RXMark").resizable().scaledToFit().opacity(0.78).padding(size * 0.12) }
    }
    var body: some View {
        Group {
            if let image, url == loadedURL { Image(uiImage: image).resizable().scaledToFill() }
            else { placeholder }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .task(id: Request(url: url, pixels: CoverStore.bucket(size * scale))) {
            guard let url else { image = nil; loadedURL = nil; return }
            let cover = await CoverStore.shared.load(url, pixels: CoverStore.bucket(size * scale))
            guard !Task.isCancelled else { return }
            withAnimation(reduce ? nil : .easeOut(duration: 0.18)) {
                image = cover
                loadedURL = url
            }
        }
        .accessibilityHidden(true)
    }

    private struct Request: Equatable {
        let url: URL?
        let pixels: Int
    }
}

struct IconAction: View {
    var title: String
    var icon: String
    var size: CGFloat = 20
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .semibold))
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }
}

struct EmptyBlock: View {
    let title: String
    let description: String
    var icon: String = "music.note.list"
    var body: some View {
        ContentUnavailableView(title, systemImage: icon, description: Text(description))
            .frame(maxWidth: .infinity).padding(.vertical, 16)
    }
}
