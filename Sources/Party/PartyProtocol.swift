import Foundation

/// Wire types for backend/protocol and backend/party. Only the fields used here
/// are decoded. In particular neither an avatar nor a remote URL is loaded.
enum PartyProtocol {
    static func code(_ input: String) -> String? {
        let cleaned = input.uppercased().filter { $0.isLetter || $0.isNumber }
            .replacingOccurrences(of: "I", with: "1")
            .replacingOccurrences(of: "L", with: "1")
            .replacingOccurrences(of: "O", with: "0")
        let alphabet = "0123456789ABCDEFGHJKMNPQRSTUVWXYZ"
        guard cleaned.count == 6, cleaned.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return cleaned
    }

    static func baseURL(_ address: String) -> URL? {
        guard let base = URL(string: address.trimmed),
              base.scheme?.lowercased() == "https", let host = base.host, !host.isEmpty,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { return nil }
        return base
    }

    static func socketRequest(origin: URL, code: String, token: String) throws -> URLRequest {
        guard Self.code(code) == code, !token.isEmpty, token.utf8.count <= 256,
              token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              baseURL(origin.absoluteString) != nil,
              var target = URLComponents(url: origin.appending(path: "ws/parties/\(code)"),
                                         resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        target.scheme = "wss"
        guard let url = target.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    struct Invitation: Encodable {
        let displayName: String
        // New IDs per join. Only the short-lived room token is reused on reconnection.
        let userId = UUID().uuidString
        let deviceId = UUID().uuidString
    }

    struct Member: Decodable, Identifiable {
        let memberId: String
        let displayName: String
        let isHost: Bool
        let connected: Bool
        var id: String { memberId }
    }

    struct Song: Codable, Equatable {
        let videoId: String
        let title: String
        let artist: String
        let durationMs: Int?

        init?(_ track: Track) {
            switch track.source {
            case .local, .spotify, .youtube: return nil
            case .yandex: videoId = "yandex:" + track.key
            case .vk: videoId = "vk-audio:" + track.key.replacingOccurrences(of: "_", with: ":")
            case .soundcloud: videoId = track.key
            }
            guard !track.title.contains("://"), !track.artist.contains("://") else { return nil }
            title = Self.limited(track.title)
            artist = Self.limited(track.artist)
            durationMs = track.duration.isFinite && track.duration > 0
                ? Int(min(track.duration, 86_400) * 1_000) : nil
            guard let restored = localTrack, restored.id == track.id else { return nil }
        }

        private static func limited(_ string: String) -> String {
            var result = ""
            for character in string {
                let piece = String(character)
                guard result.utf8.count + piece.utf8.count <= 300 else { break }
                result += piece
            }
            return result
        }

        // Treat videoId as an opaque catalogue key. Never open a URL sent by a peer.
        var localTrack: Track? {
            guard videoId.utf8.count <= 128 else { return nil }
            let parts = videoId.components(separatedBy: ":")
            let key: String
            let source: Source
            if parts.count == 2, parts[0] == "yandex", UInt64(parts[1]) != nil {
                key = parts[1]
                source = .yandex
            } else if parts.count == 3, parts[0] == "vk-audio",
                      Int64(parts[1]) != nil, UInt64(parts[2]) != nil {
                key = "\(parts[1])_\(parts[2])"
                source = .vk
            } else if parts.count == 3, parts[0] == "soundcloud", parts[1] == "tracks",
                      UInt64(parts[2]) != nil {
                key = videoId
                source = .soundcloud
            } else {
                return nil
            }
            return Track(source: source, key: key, title: title, artist: artist,
                         duration: Double(max(0, durationMs ?? 0)) / 1_000)
        }
    }

    struct Playback: Decodable {
        let track: Song?
        let seq: Int
        let isPlaying: Bool
        let positionMs: Double
        let anchorMs: Double

        func seconds(at serverMs: Double) -> Double {
            let passed = isPlaying ? max(0, serverMs - anchorMs) : 0
            let duration = Double(track?.durationMs ?? 0)
            let end = duration > 0 ? duration : 86_400_000
            return max(0, min(positionMs + passed, end)) / 1_000
        }
    }

    struct Snapshot: Decodable {
        let members: [Member]
        let maxMembers: Int
        let hostOnlyControl: Bool
        let playback: Playback
        let serverMs: Double
    }

    struct Membership: Decodable {
        let code: String
        let token: String
        let you: Member
        let party: Snapshot
    }

    struct Frame: Decodable {
        let type: String
        let party: Snapshot?
        let playback: Playback?
        let members: [Member]?
        let hostOnlyControl: Bool?
        let maxMembers: Int?
        let clientMs: Double?
        let serverMs: Double?
    }

    struct Command: Encodable {
        var type = "control"
        var action: String? = nil
        var track: Song? = nil
        var positionMs: Int? = nil
        var isPlaying: Bool? = nil
        var enabled: Bool? = nil
        var clientMs: Int64? = nil
    }
}

struct PartyClock {
    private(set) var offset = 0.0
    private var bestRoundTrip = Double.infinity

    mutating func record(sent: Double, received: Double, server: Double) {
        let elapsed = received - sent
        guard elapsed >= 0, elapsed < bestRoundTrip, server.isFinite else { return }
        bestRoundTrip = elapsed
        offset = server - (sent + received) / 2
    }

    static var now: Double { Date().timeIntervalSince1970 * 1_000 }
    var serverNow: Double { Self.now + offset }
}
