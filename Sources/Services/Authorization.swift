import Combine
import SwiftUI
import WebKit
import AuthenticationServices
import UIKit

struct LoginRequest: Identifiable {
    let id = UUID()
    let source: Source
    let url: URL
    let state: String

    static func begin(_ source: Source, catalog: Catalog) async throws -> Self {
        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let url: URL
        switch source {
        case .yandex: url = try Yandex.loginURL(state: state)
        case .vk: url = try VK.loginURL(state: state)
        case .soundcloud: url = try await catalog.soundcloud.loginURL(state: state)
        case .spotify, .youtube: throw RXError.message("Откройте системный вход в разделе «Источники».")
        case .local: throw RXError.message("Для локальных файлов вход не нужен.")
        }
        return Self(source: source, url: url, state: state)
    }

    /// Ignore ordinary browsing. A result is accepted only from the provider's
    /// return URL, in the main frame, and for this particular login.
    func callback(_ url: URL) throws -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.user == nil, c.password == nil, c.port == nil,
              let host = c.host?.lowercased() else { return nil }
        switch source {
        case .yandex:
            guard c.scheme == "https", ["oauth.yandex.ru", "oauth.yandex.com", "music.yandex.ru"].contains(host)
            else { return nil }
        case .vk: guard c.scheme == "https", host == "oauth.vk.com", c.path == "/blank.html" else { return nil }
        case .soundcloud: guard c.scheme == "rxmusic", host == "oauth", c.path == "/soundcloud" else { return nil }
        case .local, .spotify, .youtube: return nil
        }
        var values = c.queryItems ?? []
        if let fragment = c.percentEncodedFragment {
            values += URLComponents(string: "?" + fragment)?.queryItems ?? []
        }
        let name = source == .soundcloud ? "code" : "access_token"
        let results = values.filter { $0.name == name }
        if values.contains(where: { $0.name == "error" }) { throw RXError.message("Сервис отклонил вход.") }
        guard !results.isEmpty else { return nil }
        let states = values.filter { $0.name == "state" }
        guard !state.isEmpty, states.count == 1, states.first?.value == state,
              results.count == 1, let value = results[0].value, !value.isEmpty,
              value.count <= 8192, value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw RXError.message("Не удалось подтвердить сессию входа. Откройте её заново.")
        }
        return value
    }
}

struct LoginSheet: View {
    let request: LoginRequest
    let complete: (Result<String, Error>) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var pageHost = ""
    var body: some View {
        NavigationStack {
            LoginBrowser(request: request, pageHost: $pageHost, complete: complete)
                .navigationTitle(pageHost.isEmpty ? request.source.name : pageHost)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Image(systemName: "lock.shield").accessibilityLabel("Вход через сайт сервиса")
                    }
                }
        }
        .onOpenURL { url in
            guard request.source == .soundcloud else { return }
            do { if let code = try request.callback(url) { complete(.success(code)) } }
            catch { complete(.failure(error)) }
        }
    }
}

private struct LoginBrowser: UIViewRepresentable {
    let request: LoginRequest
    @Binding var pageHost: String
    let complete: (Result<String, Error>) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(owner: self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = context.coordinator
        browser.uiDelegate = context.coordinator
        browser.allowsBackForwardNavigationGestures = true
        browser.load(URLRequest(url: request.url))
        return browser
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ browser: WKWebView, coordinator: Coordinator) {
        coordinator.finished = true
        browser.stopLoading()
        browser.navigationDelegate = nil
        browser.uiDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let owner: LoginBrowser
        var finished = false
        init(owner: LoginBrowser) { self.owner = owner }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard !finished, webView.url?.scheme == "https" else { return }
            owner.pageHost = webView.url?.host ?? ""
        }

        private func finish(_ result: Result<String, Error>) {
            guard !finished else { return }
            finished = true
            owner.complete(result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard !finished, let url = action.request.url else { decisionHandler(.cancel); return }
            if action.targetFrame?.isMainFrame == true {
                do {
                    if let response = try owner.request.callback(url) {
                        decisionHandler(.cancel)
                        finish(.success(response))
                        return
                    }
                } catch {
                    decisionHandler(.cancel)
                    finish(.failure(error))
                    return
                }
            }
            let secure = url.scheme == "https" && url.user == nil && url.password == nil && (url.port ?? 443) == 443
            decisionHandler(secure || url.absoluteString == "about:blank" ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let url = webView.url else { return }
            do { if let response = try owner.request.callback(url) { finish(.success(response)) } }
            catch { finish(.failure(error)) }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil && navigationAction.request.url?.scheme == "https" {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            finish(.failure(RXError.message("Не удалось открыть страницу входа. Проверьте соединение.")))
        }
    }
}

/// iOS owns the Google and Spotify pages. The app receives only the registered
/// callback URL. It has no access to the page, browser storage or credentials.
@MainActor
final class OAuthBrowser: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var anchor: UIWindow?
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?
    private var activeID: UUID?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    func open(_ request: NativeLogin) async throws -> URL {
        try Task.checkCancellation()
        guard session == nil, let scheme = URL(string: request.redirect)?.scheme,
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?.keyWindow else {
            throw RXError.message("Окно входа недоступно. Повторите попытку.")
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                anchor = window
                activeID = id
                pending = continuation
                let browser = ASWebAuthenticationSession(url: request.url, callbackURLScheme: scheme) {
                    [weak self] url, error in
                    Task { @MainActor in
                        guard let self, self.activeID == id else { return }
                        if let url { self.finish(.success(url)) }
                        else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                            self.finish(.failure(CancellationError()))
                        } else {
                            self.finish(.failure(RXError.message("Не удалось завершить вход. Повторите попытку.")))
                        }
                    }
                }
                browser.presentationContextProvider = self
                browser.prefersEphemeralWebBrowserSession = true
                session = browser
                if !browser.start() {
                    finish(.failure(RXError.message("Не удалось открыть защищённое окно входа.")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.activeID == id else { return }
                self.session?.cancel()
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let completion = pending
        pending = nil
        activeID = nil
        session = nil
        anchor = nil
        completion?.resume(with: result)
    }
}
