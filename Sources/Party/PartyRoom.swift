import Combine
import Foundation

@MainActor
final class PartyRoom: ObservableObject {
    // The connection stays alive when the user returns to the player to pick a song.
    static let shared = PartyRoom()
    @Published private(set) var code = ""
    @Published private(set) var members: [PartyProtocol.Member] = []
    @Published private(set) var capacity = 5
    @Published private(set) var hostOnly = false
    @Published private(set) var playback: PartyProtocol.Playback?
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    @Published private(set) var following = false
    @Published var notice: String?

    private var memberID = ""
    private var ticket: (origin: URL, token: String)?
    private var clock = PartyClock()
    private var socket: URLSessionWebSocketTask?
    private var connection: Task<Void, Never>?
    private var heartbeats: Task<Void, Never>?
    private var adjustment: Task<Void, Never>?
    private weak var player: Player?
    private var syncedID: String?
    private var sessionID = UUID()

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config, delegate: PartyRedirects(), delegateQueue: nil)
    }()

    var host: Bool { members.first { $0.id == memberID }?.isHost == true }
    var mayControl: Bool { connected && (host || !hostOnly) }
    var inRoom: Bool { !code.isEmpty }
    var position: Double { playback?.seconds(at: clock.serverNow) ?? 0 }
    func isMe(_ member: PartyProtocol.Member) -> Bool { member.memberId == memberID }

    func join(origin: String, name: String, input: String?, player: Player) {
        guard !busy, !inRoom else { return }
        guard let base = PartyProtocol.baseURL(origin) else {
            notice = "Укажите адрес сервера RX Playa с HTTPS."
            return
        }
        let nickname = name.trimmed
        guard (1...80).contains(nickname.utf8.count) else {
            notice = "Укажите короткое имя для комнаты."
            return
        }
        var endpoint = base.appending(path: "api/parties")
        if let input {
            guard let normalized = PartyProtocol.code(input) else {
                notice = "В коде комнаты должно быть шесть латинских букв или цифр."
                return
            }
            endpoint = endpoint.appending(path: "\(normalized)/join")
        }
        self.player = player
        busy = true
        notice = nil
        let current = sessionID
        connection = Task {
            do {
                var request = URLRequest(url: endpoint)
                request.httpMethod = "POST"
                request.httpBody = try JSONEncoder().encode(PartyProtocol.Invitation(displayName: nickname))
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let sent = PartyClock.now
                let (data, response) = try await session.data(for: request)
                let received = PartyClock.now
                guard current == sessionID else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                switch status {
                case 200...201: break
                case 404: throw RXError.message("Такой комнаты нет. Проверьте код и сервер.")
                case 409: throw RXError.message("Все места в комнате заняты.")
                case 429: throw RXError.message("Слишком много попыток. Попробуйте позже.")
                default: throw RXError.message("Сервер комнаты вернул ошибку HTTP \(status).")
                }
                let reply = try JSONDecoder().decode(PartyProtocol.Membership.self, from: data)
                let requestWS = try PartyProtocol.socketRequest(origin: base, code: reply.code, token: reply.token)
                clock = PartyClock()
                clock.record(sent: sent, received: received, server: reply.party.serverMs)
                code = reply.code
                memberID = reply.you.id
                ticket = (base, reply.token)
                applyMembers(reply.party)
                following = input != nil
                await listen(requestWS, current: current)
            } catch {
                if current == sessionID { leave(); notice = error.localizedDescription }
            }
        }
    }

    private func listen(_ request: URLRequest, current: UUID) async {
        var attempts = 0
        while current == sessionID && !Task.isCancelled {
            let channel = session.webSocketTask(with: request)
            channel.maximumMessageSize = 128 * 1024
            socket = channel
            channel.resume()
            do {
                while current == sessionID && !Task.isCancelled {
                    let message = try await channel.receive()
                    guard current == sessionID else { return }
                    let data: Data
                    switch message {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: continue
                    }
                    let frame = try JSONDecoder().decode(PartyProtocol.Frame.self, from: data)
                    if frame.type == "welcome" { attempts = 0 }
                    receive(frame)
                }
            } catch {
                guard current == sessionID else { return }
                connected = false
                busy = true
                heartbeats?.cancel()
                adjustment?.cancel()
                channel.cancel(with: .goingAway, reason: nil)
                attempts += 1
                guard attempts <= 3 else {
                    leave()
                    notice = "Связь с комнатой потеряна. Войдите по коду ещё раз."
                    return
                }
                do { try await Task.sleep(for: .seconds(attempts * 2)) } catch { return }
            }
        }
    }

    private func applyMembers(_ party: PartyProtocol.Snapshot) {
        members = party.members
        capacity = party.maxMembers
        hostOnly = party.hostOnlyControl
    }

    private func receive(_ frame: PartyProtocol.Frame) {
        switch frame.type {
        case "welcome":
            guard let party = frame.party else { return }
            connected = true
            busy = false
            applyMembers(party)
            accept(party.playback)
            heartbeats?.cancel()
            heartbeats = Task {
                var count = 0
                while !Task.isCancelled {
                    send(.init(type: "ping", clientMs: Int64(PartyClock.now)))
                    count += 1
                    do { try await Task.sleep(for: .seconds(count < 3 ? 1 : 15)) } catch { return }
                }
            }
        case "members":
            if let value = frame.members { members = value }
            if let value = frame.maxMembers { capacity = value }
            if let value = frame.hostOnlyControl { hostOnly = value }
        case "state":
            if let state = frame.playback { accept(state) }
        case "pong":
            if let sent = frame.clientMs, let server = frame.serverMs {
                clock.record(sent: sent, received: PartyClock.now, server: server)
            }
        case "error": notice = "Сервер отклонил действие. Проверьте права в комнате."
        case "bye": leave(); notice = "Вы покинули комнату."
        default: break
        }
    }

    private func send(_ command: PartyProtocol.Command) {
        guard let socket, connected, let data = try? JSONEncoder().encode(command) else { return }
        let message = String(decoding: data, as: UTF8.self)
        Task {
            do { try await socket.send(.string(message)) }
            catch { if self.socket === socket { socket.cancel(with: .goingAway, reason: nil) } }
        }
    }

    func shareCurrent() {
        guard host, connected, let player, let current = player.current,
              let song = PartyProtocol.Song(current) else { return }
        notice = nil
        following = true
        syncedID = nil
        let pos = Int(min(86_400, max(0, player.audio.elapsed)) * 1_000)
        send(.init(action: "setTrack", track: song, positionMs: pos, isPlaying: player.audio.isPlaying))
    }

    func restrict(_ value: Bool) {
        if host { send(.init(action: "setHostOnlyControl", enabled: value)) }
    }

    func control(_ action: String) {
        if mayControl { send(.init(action: action)) }
    }

    func seek(by delta: Double) {
        guard mayControl, let playback else { return }
        let end = Double(playback.track?.durationMs ?? 86_400_000) / 1_000
        let target = max(0, min(position + delta, end, 86_400))
        send(.init(action: "seek", positionMs: Int(target * 1_000)))
    }

    func follow(_ value: Bool) {
        following = value
        adjustment?.cancel()
        syncedID = nil
        if value, let playback { accept(playback, force: true) }
    }

    private func accept(_ state: PartyProtocol.Playback, force: Bool = false) {
        if let known = playback, state.seq < known.seq { return }
        let changed = force || state.seq != playback?.seq
        playback = state
        guard following, let song = state.track, let player else { return }
        guard let track = song.localTrack else {
            follow(false)
            notice = "Этот источник не поддерживается на iPhone."
            return
        }
        if !changed {
            // Periodic server frames fix drift but never undo a local pause, a
            // headphone disconnect, a sleep timer or a switch to another song.
            guard syncedID == track.id else { return }
            if player.current?.id != track.id {
                follow(false)
            } else if !player.loading, !player.audio.buffering, player.audio.isPlaying,
                      state.isPlaying, abs(player.audio.elapsed - position) > 1 {
                player.audio.seek(position)
            }
            return
        }

        adjustment?.cancel()
        adjustment = Task {
            let wait = state.anchorMs - clock.serverNow
            if wait > 0 && state.isPlaying {
                do { try await Task.sleep(for: .milliseconds(Int(min(wait, 2_000)))) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let target = position
            if track.duration > 0, target >= track.duration {
                if player.current?.id == track.id { player.audio.pause() }
                return
            }
            if player.current?.id != track.id || (!player.loading && player.streamingQuality.isEmpty) {
                var resolved = (player.library.files + player.library.favorites + player.library.recent)
                    .first(where: { $0.id == track.id }) ?? track
                if track.source == .soundcloud, resolved.permalink == nil,
                   Keychain.read("soundcloud") == nil {
                    // Anonymous SoundCloud resolution requires an exact catalogue
                    // match with a public permalink retrieved on this phone.
                    let query = "\(track.artist) \(track.title)"
                    let rows = try? await player.catalog.soundcloud.search(query)
                    guard !Task.isCancelled else { return }
                    guard let found = rows?.first(where: { $0.id == track.id }) else {
                        follow(false)
                        notice = "Не удалось найти этот трек в открытом каталоге SoundCloud."
                        return
                    }
                    resolved = found
                }
                player.play([resolved], start: position, autoplay: state.isPlaying)
            }
            syncedID = track.id
            while player.loading && player.current?.id == track.id {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled, player.current?.id == track.id, !player.streamingQuality.isEmpty else { return }
            if !state.isPlaying { player.audio.pause() }
            if abs(player.audio.elapsed - position) > 0.4 { player.audio.seek(position) }
            if state.isPlaying && !player.audio.isPlaying { player.audio.play() }
        }
    }

    func leave() {
        let previous = ticket
        let oldCode = code
        sessionID = UUID()
        connection?.cancel()
        heartbeats?.cancel()
        adjustment?.cancel()
        connection = nil
        heartbeats = nil
        adjustment = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        ticket = nil
        playback = nil
        memberID = ""
        members = []
        code = ""
        busy = false
        following = false
        connected = false
        player = nil
        syncedID = nil
        notice = nil
        if let previous {
            var request = URLRequest(url: previous.origin.appending(path: "api/parties/\(oldCode)/leave"))
            request.httpMethod = "POST"
            request.setValue("Bearer " + previous.token, forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 5
            Task { _ = try? await session.data(for: request) }
        }
    }
}

private final class PartyRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
