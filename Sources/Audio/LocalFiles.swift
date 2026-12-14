import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// File URLs in an app sandbox can change on update. Persist only names relative
/// to the application's music directory, including for downloaded copies.
enum LocalFiles {
    private static let directory = URL.applicationSupportDirectory
        .appendingPathComponent("Audio", isDirectory: true)

    private static func resolve(_ name: String?) -> URL? {
        guard let name, !name.isEmpty, name != ".", name != "..",
              name == (name as NSString).lastPathComponent else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    static func audioURL(_ track: Track) -> URL? { resolve(track.localFile) }
    static func coverURL(_ track: Track) -> URL? { resolve(track.localCover) ?? track.artwork }

    /// The caller checks that no other entry references these files.
    static func remove(_ track: Track) throws {
        for url in [resolve(track.localFile), resolve(track.localCover)].compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    static func importFile(_ url: URL, fileExtension: String? = nil) async throws -> Track {
        guard url.isFileURL else { throw ImportError.unsupported }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: staging) }
        try copyFromProvider(url, to: staging)
        let ext = try audioExtension(of: staging, hint: fileExtension ?? url.pathExtension)
        let stagedAudio = staging.appendingPathExtension(ext)
        try manager.moveItem(at: staging, to: stagedAudio)
        defer { try? manager.removeItem(at: stagedAudio) }

        let id = try digest(stagedAudio)
        let destination = directory.appendingPathComponent(id).appendingPathExtension(ext)
        let asset = AVURLAsset(url: stagedAudio)
        let seconds: Double
        if let file = try? AVAudioFile(forReading: stagedAudio), file.length > 0 {
            seconds = Double(file.length) / file.processingFormat.sampleRate
        } else {
            let isPlayable = try await asset.load(.isPlayable)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard isPlayable, !tracks.isEmpty else { throw ImportError.unsupported }
            seconds = try await asset.load(.duration).seconds
        }
        guard seconds.isFinite, seconds > 0 else { throw ImportError.unsupported }
        let tags = (try? await asset.load(.commonMetadata)) ?? []
        let flac = ext == "flac" ? (try? FLACTags(file: stagedAudio)) : nil
        let vorbis = flac?.fields ?? [:]

        func tag(_ key: AVMetadataKey) async -> String? {
            guard let item = tags.first(where: { $0.commonKey == key }),
                  let value = try? await item.load(.stringValue) else { return nil }
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
        }
        let title = await tag(.commonKeyTitle) ?? vorbis["TITLE"] ?? url.deletingPathExtension().lastPathComponent
        let artist = await tag(.commonKeyArtist) ?? vorbis["ARTIST"] ?? vorbis["ALBUMARTIST"] ?? "Неизвестный исполнитель"
        let album = await tag(.commonKeyAlbumName) ?? vorbis["ALBUM"] ?? ""
        let artwork = tags.first { $0.commonKey == .commonKeyArtwork }
        let data = (try? await artwork?.load(.dataValue)) ?? flac?.cover
        try Task.checkCancellation()
        if !manager.fileExists(atPath: destination.path) {
            do {
                try manager.moveItem(at: stagedAudio, to: destination)
            } catch {
                // Concurrent imports can converge on the same content hash.
                guard manager.fileExists(atPath: destination.path) else { throw error }
            }
        }
        let cover = directory.appendingPathComponent(id).appendingPathExtension("jpg")
        if let data, let jpeg = thumbnail(data) { try? jpeg.write(to: cover, options: .atomic) }
        return Track(
            source: .local, key: id, title: title, artist: artist, album: album,
            duration: seconds, localFile: destination.lastPathComponent,
            localCover: manager.fileExists(atPath: cover.path) ? cover.lastPathComponent : nil,
            isrc: vorbis["ISRC"]
        )
    }

    /// The coordinated read materializes cloud documents before the security
    /// scope is relinquished. App-owned URLSession downloads need no scope.
    private static func copyFromProvider(_ source: URL, to staging: URL) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
            do {
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else {
                    throw ImportError.unsupported
                }
                try FileManager.default.copyItem(at: url, to: staging)
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: staging.path
                )
            } catch {
                copyError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
    }

    static func audioExtension(of url: URL, hint: String) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let bytes = [UInt8](try file.read(upToCount: 12) ?? Data())
        if bytes.starts(with: "fLaC".utf8) { return "flac" }
        if ["RIFF", "RF64", "RIFX", "BW64"].contains(where: { bytes.starts(with: $0.utf8) }),
           bytes.dropFirst(8).starts(with: "WAVE".utf8) { return "wav" }
        if bytes.dropFirst(4).starts(with: "ftyp".utf8) { return "m4a" }
        if bytes.starts(with: "FORM".utf8) { return "aiff" }
        if bytes.starts(with: "caff".utf8) { return "caf" }
        if ["mp3", "m4a", "aac", "mp4", "flac", "wav", "aiff", "aif", "caf"].contains(hint.lowercased()) {
            return hint.lowercased()
        }
        if bytes.starts(with: "ID3".utf8) { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xff, (bytes[1] & 0xe0) == 0xe0 {
            return bytes[1] & 0x06 == 0 ? "aac" : "mp3"
        }
        throw ImportError.unsupported
    }

    private static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 512 * 1_024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_024
        ]
        let output = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(
                output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
              ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    private enum ImportError: LocalizedError {
        case unsupported
        var errorDescription: String? { "Не удалось открыть аудиофайл. Проверьте формат и целостность файла." }
    }
}
