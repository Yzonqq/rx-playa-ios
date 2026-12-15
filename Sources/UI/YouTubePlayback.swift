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
                        let ticket = player.requestID
                        EmbeddedVideo(request: request) { event in
                            player.videoEvent(event, id: video.id, request: ticket)
                        }
                            .id(ticket).frame(maxWidth: .infinity).frame(height: 252)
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
                        Button {
                            player.videoEvent(.failed, id: video.id, request: player.requestID)
                        } label: {
                            Label("Другой источник звука", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity, minHeight: 48).glass(18)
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

/// Keep the video visible. The page reports only IFrame player state and
/// autoplay failures. It does not expose a media URL or sign-in credentials.
private struct EmbeddedVideo: UIViewRepresentable {
    let request: URLRequest
    let report: @MainActor (VideoEvent) -> Void

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var report: (@MainActor (VideoEvent) -> Void)?
        var watchdog: Task<Void, Never>?

        func arm() {
            watchdog?.cancel()
            watchdog = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.send(.failed)
            }
        }

        func send(_ event: VideoEvent) {
            watchdog?.cancel()
            watchdog = nil
            let callback = report
            if event != .playing { report = nil }
            callback?(event)
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let raw = message.body as? String else { return }
            if raw == "buffering" { arm() }
            else if raw == "paused" { watchdog?.cancel() }
            else if let event = VideoEvent(rawValue: raw) { send(event) }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { send(.failed) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { send(.failed) }
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { send(.failed) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsPictureInPictureMediaPlayback = false
        let observer = context.coordinator
        observer.report = report
        config.userContentController.add(observer, name: "rxVideo")
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = observer
        browser.scrollView.isScrollEnabled = false
        observer.arm()
        let id = request.url?.lastPathComponent ?? ""
        let referrer = request.value(forHTTPHeaderField: "Referer") ?? ""
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>body,html,#yt {width:100%;height:100%;margin:0;background:#000}</style></head>
        <body><div id="yt"></div><script>
        const report = s => window.webkit.messageHandlers.rxVideo.postMessage(s);
        function onYouTubeIframeAPIReady() {
          new YT.Player('yt', {
            videoId:'\(id)', width:'100%', height:'100%',
            playerVars:{playsinline:1, autoplay:1, origin:location.origin},
            events:{
              onReady:e=>e.target.playVideo(),
              onStateChange:e=>{
                const event = ['ended','playing','paused','buffering'][e.data];
                if (event) report(event);
              },
              onAutoplayBlocked:()=>report('failed'),
              onError:()=>report('failed')
            }
          });
        }
        </script><script src="https://www.youtube.com/iframe_api" onerror="report('failed')"></script></body></html>
        """
        browser.loadHTMLString(html, baseURL: URL(string: referrer))
        return browser
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ browser: WKWebView, coordinator: Coordinator) {
        coordinator.report = nil
        coordinator.watchdog?.cancel()
        browser.configuration.userContentController.removeScriptMessageHandler(forName: "rxVideo")
        browser.navigationDelegate = nil
        browser.pauseAllMediaPlayback(completionHandler: nil)
        browser.stopLoading()
    }
}
