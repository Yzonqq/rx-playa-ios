import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// The only HTTP metadata that may travel from an integration to a media URL.
/// In particular, never accept cookies, API credentials or caller-supplied ranges.
struct MediaHeaders: Sendable {
    private(set) var userAgent: String?
    private(set) var referer: String?

    init(_ fields: [String: String]) throws {
        for (field, value) in fields {
            guard !value.isEmpty, value.utf8.allSatisfy({ (32...126).contains($0) }),
                  value == value.trimmingCharacters(in: .whitespaces) else { throw URLError(.badURL) }
            switch field.lowercased() {
            case "user-agent" where userAgent == nil:
                userAgent = value
            case "referer" where referer == nil:
                // A public service origin or permalink. Do not copy OAuth
                // fragments, query parameters or URL-embedded credentials.
                guard let url = URL(string: value), Self.accepts(url), url.query == nil,
                      !value.contains("\\") else { throw URLError(.badURL) }
                referer = value
            default:
                throw URLError(.userAuthenticationRequired)
            }
        }
    }

    var assetOptions: [String: Any] {
        guard let userAgent else { return [:] }
        return [AVURLAssetHTTPUserAgentKey: userAgent]
    }

    private static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false &&
            url.user == nil && url.password == nil && url.fragment == nil
    }

    func request(for url: URL) throws -> URLRequest {
        guard Self.accepts(url) else { throw URLError(.unsupportedURL) }
        var result = URLRequest(url: url)
        result.httpShouldHandleCookies = false
        result.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        result.setValue(referer, forHTTPHeaderField: "Referer")
        return result
    }

    func redirected(from origin: URL, to url: URL, range: String?) -> URLRequest? {
        guard origin.host?.lowercased() == url.host?.lowercased(),
              (origin.port ?? 443) == (url.port ?? 443),
              var result = try? request(for: url) else { return nil }
        result.setValue(range, forHTTPHeaderField: "Range")
        result.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return result
    }
}

/// AVFoundation exposes a User-Agent option, but no public custom Referer
/// option. Progressive files that require one use an AVAssetResourceLoader.
/// This item owns the delegate for the entire preload -> playback handoff.
@MainActor
final class ReferencedAudioItem: AVPlayerItem {
    private let session: URLSession
    private let loader: ProgressiveLoader

    init(url: URL, headers: MediaHeaders) throws {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        parts.scheme = "rxplaya-media"
        guard let routed = parts.url else { throw URLError(.badURL) }
        let asset = AVURLAsset(url: routed, options: headers.assetOptions)
        let bridge = ProgressiveLoader(url: url, headers: headers)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 12
        let callbacks = OperationQueue()
        callbacks.maxConcurrentOperationCount = 1
        callbacks.underlyingQueue = bridge.queue
        let network = URLSession(configuration: configuration, delegate: bridge, delegateQueue: callbacks)
        bridge.session = network
        asset.resourceLoader.setDelegate(bridge, queue: bridge.queue)
        self.session = network
        self.loader = bridge
        super.init(asset: asset, automaticallyLoadedAssetKeys: nil)
    }

    func cancelRangeLoads() { loader.invalidate(session) }
    deinit { loader.invalidate(session) }
}

/// URLSession delegates and resource-loader callbacks share one serial queue.
/// No buffering of entire songs and no cross-queue dictionary access.
private final class ProgressiveLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate,
                                       @unchecked Sendable {
    let queue = DispatchQueue(label: "com.rentalx.playa.media-ranges", qos: .userInitiated)
    weak var session: URLSession?
    private let url: URL
    private let headers: MediaHeaders
    private var jobs: [Int: Job] = [:]

    private final class Job {
        let request: AVAssetResourceLoadingRequest
        let task: URLSessionDataTask
        let range: MediaRange
        var remaining: Int64 = -1

        init(_ request: AVAssetResourceLoadingRequest, task: URLSessionDataTask, range: MediaRange) {
            self.request = request
            self.task = task
            self.range = range
        }
    }

    init(url: URL, headers: MediaHeaders) {
        self.url = url
        self.headers = headers
        super.init()
    }

    func invalidate(_ owner: URLSession) {
        // Serialize teardown with creation of data tasks. A late AV request
        // must never call dataTask(with:) on an invalidated URLSession.
        queue.async {
            guard self.session === owner else { return }
            self.session = nil
            owner.invalidateAndCancel()
            for id in Array(self.jobs.keys) { self.finish(id, error: URLError(.cancelled)) }
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !request.isCancelled, request.request.url?.scheme == "rxplaya-media" else { return false }
        return start(request)
    }

    private func start(_ request: AVAssetResourceLoadingRequest) -> Bool {
        guard let session else { return false }
        do {
            let data = request.dataRequest
            let range = try MediaRange(offset: data?.requestedOffset ?? 0, current: data?.currentOffset ?? 0,
                                       length: data?.requestedLength ?? 2, toEnd: data?.requestsAllDataToEndOfResource ?? false)
            var outgoing = try headers.request(for: url)
            outgoing.setValue(range.header, forHTTPHeaderField: "Range")
            outgoing.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.dataTask(with: outgoing)
            jobs[task.taskIdentifier] = Job(request, task: task, range: range)
            task.resume()
        } catch { request.finishLoading(with: error) }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        if let match = jobs.first(where: { $0.value.request === request }) {
            jobs.removeValue(forKey: match.key)?.task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, let job = jobs[task.taskIdentifier] else {
            completionHandler(nil)
            return
        }
        completionHandler(headers.redirected(from: url, to: target, range: job.range.header))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let id = dataTask.taskIdentifier
        guard let job = jobs[id], !job.request.isCancelled else {
            completionHandler(.cancel)
            return
        }
        do {
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if response.mimeType?.lowercased().contains("mpegurl") == true { throw URLError(.unsupportedURL) }
            let length = try job.range.contentLength(http)
            job.remaining = min(job.range.end ?? length, length) - job.range.start
            if let info = job.request.contentInformationRequest {
                let mime = response.mimeType.flatMap { UTType(mimeType: $0) }
                let fallback = UTType(filenameExtension: url.pathExtension)
                let type = mime == .data || mime == nil ? fallback : mime
                if let identifier = type?.identifier, info.allowedContentTypes?.contains(identifier) != false {
                    info.contentType = identifier
                }
                info.contentLength = length
                info.isByteRangeAccessSupported = http.statusCode == 206
            }
            if job.request.dataRequest == nil || job.remaining == 0 {
                finish(id, error: nil)
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        } catch {
            finish(id, error: error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        guard let job = jobs[id], !job.request.isCancelled, let target = job.request.dataRequest else {
            dataTask.cancel()
            return
        }
        let amount = min(Int64(data.count), job.remaining)
        if amount > 0 {
            target.respond(with: data.prefix(Int(amount)))
            job.remaining -= amount
        }
        if job.remaining == 0 {
            finish(id, error: nil)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let job = jobs[task.taskIdentifier] else { return }
        // Some CDNs cap open-ended ranges. Continue only after a successful
        // partial response that actually advanced AVFoundation's offset.
        if error == nil, job.remaining > 0, !job.request.isCancelled,
           let next = job.request.dataRequest?.currentOffset, next > job.range.start,
           (task.response as? HTTPURLResponse)?.statusCode == 206, start(job.request) {
            jobs.removeValue(forKey: task.taskIdentifier)
            return
        }
        let incomplete = job.remaining != 0 ? URLError(.networkConnectionLost) : nil
        finish(task.taskIdentifier, error: error ?? incomplete)
    }

    private func finish(_ id: Int, error: Error?) {
        guard let job = jobs.removeValue(forKey: id), !job.request.isCancelled else { return }
        if let error { job.request.finishLoading(with: error) }
        else { job.request.finishLoading() }
    }
}

/// The upper bound is exclusive internally. A 206 response reports the size of
/// the slice in Content-Length and the size of the full file in Content-Range.
struct MediaRange {
    let start: Int64
    let end: Int64?
    var header: String { "bytes=\(start)-" + (end.map { String($0 - 1) } ?? "") }

    init(offset: Int64, current: Int64, length: Int, toEnd: Bool) throws {
        guard offset >= 0, current >= 0 else { throw URLError(.badURL) }
        start = max(offset, current)
        if toEnd {
            end = nil
        } else {
            let (limit, overflow) = offset.addingReportingOverflow(Int64(length))
            guard !overflow, limit > start else { throw URLError(.badURL) }
            end = limit
        }
    }

    func contentLength(_ response: HTTPURLResponse) throws -> Int64 {
        if response.statusCode == 200, start == 0, response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        guard response.statusCode == 206,
              let value = response.value(forHTTPHeaderField: "Content-Range")?.lowercased(),
              value.hasPrefix("bytes ") else { throw URLError(.badServerResponse) }
        let parts = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let length = Int64(parts[1]), length > start else {
            throw URLError(.badServerResponse)
        }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == start, let last = Int64(bounds[1]),
              last >= start, last < length else { throw URLError(.badServerResponse) }
        return length
    }
}
