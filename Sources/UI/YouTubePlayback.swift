import SwiftUI
import WebKit

/// YouTube runs in its own visible first-party player. No media URLs or audio
/// samples are exposed to AVFoundation, the preloader, or the offline library.
struct YouTubePlayback: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var player: Player
    @State private var visible = false
    let video: Track

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if visible && phase == .active, let request = Self.request(video.key) {
                        EmbeddedVideo(request: request)
                            .id(video.key).frame(maxWidth: .infinity).frame(height: 252)
                    } else {
                        Color.black.frame(height: 252)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text(video.title).font(.title3.bold())
                        Text(video.artist).foregroundStyle(.secondary)
                        if let url = video.permalink {
                            Link(destination: url) {
                                Label("Открыть на YouTube", systemImage: "arrow.up.right.square")
                                    .frame(minHeight: 44)
                            }
                        }
                        if player.current?.source == .spotify {
                            Text("Совпадение для Spotify по исполнителю, названию и длительности.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if player.index + 1 < player.queue.count || player.wave {
                            Button { player.next() } label: {
                                Label("Следующий трек", systemImage: "forward.fill")
                                    .frame(maxWidth: .infinity, minHeight: 48).glass(18)
                            }
                        }
                    }.padding(.horizontal, 16)
                }
            }
            .navigationTitle("YouTube").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .presentationDetents([.large])
    }

    nonisolated static func request(_ id: String) -> URLRequest? {
        guard id.range(of: #"^[0-9A-Za-z_-]{11}$"#, options: .regularExpression) != nil,
              let bundle = Bundle.main.bundleIdentifier,
              let url = URL(string: "https://www.youtube.com/embed/\(id)?playsinline=1&autoplay=1") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://" + bundle.lowercased() + "/", forHTTPHeaderField: "Referer")
        return request
    }
}

private struct EmbeddedVideo: UIViewRepresentable {
    let request: URLRequest

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = false
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.load(request)
        return browser
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ browser: WKWebView, coordinator: ()) {
        browser.pauseAllMediaPlayback(completionHandler: nil)
        browser.stopLoading()
    }
}
