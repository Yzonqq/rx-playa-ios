import Foundation
import WebKit

/// Guest search reads only rendered catalogue links and labels. The web
/// session is isolated from login, has no native message bridge and is
/// discarded on completion, cancellation or timeout.
@MainActor
final class SpotifyWebSearch: NSObject, WKNavigationDelegate {
    private var result: SearchBatch?
    private var failed = false
    private var evaluating = false

    func search(_ term: String) async throws -> SearchBatch {
        try Task.checkCancellation()
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_~")
        guard term != ".", term != "..",
              let escaped = term.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://open.spotify.com/search/" + escaped + "/tracks") else {
            throw SocialHTTP.Failure.invalid
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let browser = WKWebView(frame: CGRect(x: 0, y: 0, width: 1100, height: 900), configuration: configuration)
        browser.navigationDelegate = self
        defer {
            browser.stopLoading()
            browser.navigationDelegate = nil
        }
        browser.load(URLRequest(url: url, timeoutInterval: 6))
        for _ in 0..<24 {
            try await Task.sleep(for: .milliseconds(250))
            if failed { break }
            if let result, !result.items.isEmpty { return result }
            guard !evaluating, browser.url?.host == "open.spotify.com" else { continue }
            evaluating = true
            browser.evaluateJavaScript(Self.listing) { [weak self] value, _ in
                guard let self else { return }
                self.evaluating = false
                guard let rows = value as? [[String: String]], !rows.isEmpty else { return }
                self.result = Self.batch(rows)
            }
        }
        if let result, !result.webArtists.isEmpty || !result.webAlbums.isEmpty { return result }
        throw RXError.message("Открытый каталог не вернул треки. Войдите в Spotify или вставьте ссылку на трек.")
    }

    nonisolated static func batch(_ rows: [[String: String]]) -> SearchBatch {
        var batch = SearchBatch()
        var seen = Set<String>()
        for row in rows {
            guard let href = row["href"], let title = SocialHTTP.text(row["title"]),
                  let link = URL(string: href), let type = row["type"],
                  let key = PublicCatalog.spotifyID(href, kind: type), seen.insert(type + key).inserted else { continue }
            let artist = SocialHTTP.text(row["artist"]) ?? ""
            let image = SocialHTTP.https(row["cover"], hosts: ["scdn.co", "spotifycdn.com"])
            if type == "track" {
                let seconds = PublicCatalog.seconds(row["length"] ?? "")
                guard !artist.isEmpty, seconds > 0 else { continue }
                batch.items.append(Track(source: .spotify, key: key, title: title, artist: artist,
                                         duration: seconds, artwork: image, permalink: link))
            } else {
                let entity = SearchEntity(source: .spotify, name: title, subtitle: artist, link: link, artwork: image)
                if type == "album" { batch.webAlbums.append(entity) }
                if type == "artist" { batch.webArtists.append(entity) }
            }
        }
        return batch
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let target = navigationAction.request.url, SocialHTTP.safeURL(target),
              target.host == "open.spotify.com" else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed = true }

    private static let listing = #"""
    (() => {
      if (location.origin !== 'https://open.spotify.com') return [];
      const list = [];
      const root = document.querySelector('main') || document;
      const link = a => a.href.split(/[?#]/)[0];
      const text = a => (a.innerText || a.getAttribute('aria-label') || '').trim();
      const names = row => [...row.querySelectorAll('a[href*="/artist/"]')].map(text).filter(Boolean).join(', ');
      const art = row => row.querySelector('img')?.src || '';
      for (const a of root.querySelectorAll('a[href*="/track/"]')) {
        const row = a.closest('[data-testid="tracklist-row"],[role=row],li');
        if (!row) continue;
        const time = row.innerText.match(/\b(?:\d+:)?\d{1,3}:[0-5]\d\b/g);
        if (!time || !names(row) || !text(a)) continue;
        list.push({type:'track',href:link(a),title:text(a),artist:names(row),length:time.pop(),cover:art(row)});
      }
      for (const type of ['artist','album']) {
        for (const a of root.querySelectorAll('a[href*="/'+type+'/"]')) {
          const card = a.closest('[data-encore-id=card],[data-testid=card]') || a;
          list.push({type,href:link(a),title:text(a),artist:type==='album'?names(card):'',cover:art(card)});
        }
      }
      return list;
    })()
    """#
}
