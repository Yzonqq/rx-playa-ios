import ImageIO
import UIKit

/// Avoid decoding the original cover for each of the dock, list, sleeve and backdrop.
actor CoverStore {
    static let shared = CoverStore()

    private let thumbnails = NSCache<NSString, UIImage>()
    private var requests = [URL: Task<Data?, Never>]()
    private var generation = 0

    init() {
        thumbnails.totalCostLimit = 32 * 1_024 * 1_024
        thumbnails.countLimit = 150
    }

    nonisolated static func bucket(_ pixels: CGFloat) -> Int {
        [128, 256, 512, 1024].first { CGFloat($0) >= pixels } ?? 1280
    }

    func clear() {
        generation &+= 1
        thumbnails.removeAllObjects()
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
    }

    func load(_ url: URL, pixels: Int) async -> UIImage? {
        guard url.isFileURL || url.scheme == "https", !Task.isCancelled else { return nil }
        let key = "\(pixels):\(url.absoluteString)" as NSString
        if let value = thumbnails.object(forKey: key) { return value }
        let version = generation
        let payload: Data?
        if let pending = requests[url] {
            payload = await pending.value
        } else {
            let pending = Task<Data?, Never>(priority: .utility) {
                guard !Task.isCancelled else { return nil }
                if url.isFileURL { return try? Data(contentsOf: url, options: .mappedIfSafe) }
                var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
                request.httpShouldHandleCookies = false
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse, http.statusCode == 200,
                      response.url?.scheme == "https" else { return nil }
                return data
            }
            requests[url] = pending
            payload = await pending.value
            if generation == version { requests[url] = nil }
        }
        guard !Task.isCancelled, generation == version, let payload, payload.count <= 20_000_000 else { return nil }
        if let value = thumbnails.object(forKey: key) { return value }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard let source = CGImageSourceCreateWithData(payload as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let result = UIImage(cgImage: image)
        thumbnails.setObject(result, forKey: key, cost: image.bytesPerRow * image.height)
        return result
    }
}
