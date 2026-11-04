import Foundation
import Network

/// Google Cast on port 8009, for Android TVs and Google TVs with Chromecast built in. Files play in the Default Media
/// Receiver, which fetches them from this Mac the way Samsung's DLNA renderer does. Messages are CastMessage protobufs
/// carrying JSON, each preceded by its length as four big-endian bytes.
@MainActor
final class GoogleCastClient: MediaRenderer {
    private enum Namespace {
        static let connection = "urn:x-cast:com.google.cast.tp.connection"
        static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
        static let receiver = "urn:x-cast:com.google.cast.receiver"
        static let media = "urn:x-cast:com.google.cast.media"
    }

    private static let mediaReceiver = "CC1AD845"
    private static let sender = "sender-0"
    private static let platform = "receiver-0"

    let host: String
    private let waiters = WaiterSet()
    private var connection: NWConnection?
    private var reader: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var requestID = 0
    /// The running Default Media Receiver; nil once it's closed, on the TV or from here.
    private var transportID: String?
    private var sessionID: String?
    private var mediaSessionID: Int?
    /// GET_STATUS replies leave out the media once it's known.
    private var duration: Double?
    /// The receiver shows a photo as paused media with no length, and turns down PLAY and PAUSE for it.
    private var isPhoto = false

    init(host: String) {
        self.host = host
    }

    func load(_ url: URL, title: String, mime: String) async throws {
        try await open()
        let launched = try await request(Namespace.receiver, to: Self.platform, ["type": "LAUNCH", "appId": Self.mediaReceiver], timeout: 15) {
            $0.string("type") == "LAUNCH_ERROR" || Self.mediaApp(in: $0) != nil
        }
        guard let app = Self.mediaApp(in: launched), let transport = app.string("transportId") else {
            throw TVError.cast("the TV couldn't open its media player (\(launched.string("reason") ?? "launch error"))")
        }
        transportID = transport
        sessionID = app.string("sessionId")
        duration = nil
        isPhoto = mime.hasPrefix("image")
        try await send(Namespace.connection, to: transport, ["type": "CONNECT"])
        let media: JSON = [
            "contentId": url.absoluteString, "contentType": mime, "streamType": "BUFFERED",
            "metadata": ["metadataType": 0, "title": title] as JSON,
        ]
        let reply = try await request(Namespace.media, to: transport, [
            "type": "LOAD", "sessionId": sessionID ?? "", "media": media, "autoplay": true, "currentTime": 0,
        ], timeout: 30)
        guard reply.string("type") == "MEDIA_STATUS" else {
            throw TVError.cast(reply.string("type") == "LOAD_FAILED" ? "the TV couldn't play this file" : reply.string("type") ?? "load failed")
        }
        noteStatus(reply)
    }

    func play() async throws { try await media("PLAY") }
    func pause() async throws { try await media("PAUSE") }

    /// Closes the media player, so the TV goes back to what it showed before.
    func stop() async throws {
        if connection != nil, let sessionID {
            try? await send(Namespace.receiver, to: Self.platform, ["type": "STOP", "sessionId": sessionID, "requestId": 0])
        }
        close()
    }

    func status() async throws -> (state: String, elapsed: String, duration: String) {
        guard connection != nil, let transportID else { return ("STOPPED", "", "") }
        var payload: JSON = ["type": "GET_STATUS"]
        if let mediaSessionID { payload["mediaSessionId"] = mediaSessionID }
        let reply = try await request(Namespace.media, to: transportID, payload, timeout: 4)
        guard let status = (reply["status"] as? [JSON])?.first else { return ("STOPPED", "", "") }
        noteStatus(reply)
        if isPhoto { return ("PLAYING", "", "") }
        let state: String
        switch status.string("playerState") {
        case "PLAYING": state = "PLAYING"
        case "PAUSED": state = "PAUSED_PLAYBACK"
        case "BUFFERING": state = "TRANSITIONING"
        default: state = "STOPPED"
        }
        return (state, Self.clock(status["currentTime"] as? Double ?? 0), Self.clock(duration ?? 0))
    }

    /// Drops the connection and leaves whatever is playing on the TV.
    func close() {
        reader?.cancel()
        heartbeat?.cancel()
        connection?.cancel()
        connection = nil
        transportID = nil
        sessionID = nil
        mediaSessionID = nil
        waiters.failAll(TVError.closed)
    }

    private func media(_ type: String) async throws {
        guard !isPhoto else { return }
        guard let transportID, let mediaSessionID else { throw TVError.notConnected }
        requestID += 1
        try await send(Namespace.media, to: transportID, ["type": type, "mediaSessionId": mediaSessionID, "requestId": requestID])
    }

    private func open() async throws {
        guard connection == nil else { return }
        let tls = NWProtocolTLS.Options()
        let host = host
        // Cast devices use self-signed certificates; accept them on the LAN.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in
            complete(LocalNetwork.isPrivateIPv4(host))
        }, .global())
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 8009, using: NWParameters(tls: tls))
        try await connection.ready(timeout: 6)
        self.connection = connection
        try await send(Namespace.connection, to: Self.platform, ["type": "CONNECT"])
        reader = Task { [weak self] in
            while !Task.isCancelled {
                guard let message = try? await Self.receive(connection) else { break }
                self?.handle(message)
            }
            if self?.connection === connection { self?.close() }
        }
        // The device drops senders it hasn't heard from in a while.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(seconds: 5)
                try? await self?.send(Namespace.heartbeat, to: Self.platform, ["type": "PING"])
            }
        }
    }

    private func request(_ namespace: String, to destination: String, _ payload: JSON, timeout: TimeInterval,
                         match: ((JSON) -> Bool)? = nil) async throws -> JSON {
        requestID += 1
        let id = requestID
        var payload = payload
        payload["requestId"] = id
        let reply = waiters.expect(timeout: timeout, match: match ?? { $0.int("requestId") == id })
        try await send(namespace, to: destination, payload)
        return try await reply.value
    }

    private func send(_ namespace: String, to destination: String, _ payload: JSON) async throws {
        guard let connection else { throw TVError.notConnected }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        Debug.log(">> cast \(namespace) \(destination): \(json)")
        var message = ProtoWriter()
        message.int(1, 0)
        message.string(2, Self.sender)
        message.string(3, destination)
        message.string(4, namespace)
        message.int(5, 0)
        message.string(6, json)
        let length = withUnsafeBytes(of: UInt32(message.data.count).bigEndian) { Data($0) }
        try await connection.write(length + message.data)
    }

    private nonisolated static func receive(_ connection: NWConnection) async throws -> (namespace: String, source: String, payload: JSON) {
        let header = try await connection.read(exactly: 4)
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard length < 1 << 20 else { throw TVError.badResponse("cast message length") }
        let message = ProtoReader(try await connection.read(exactly: length))
        let text = message.string(6) ?? ""
        Debug.log("<< cast \(message.string(4) ?? "") \(message.string(2) ?? ""): \(text.prefix(1500))")
        let payload = (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSON) ?? [:]
        return (message.string(4) ?? "", message.string(2) ?? "", payload)
    }

    private func handle(_ message: (namespace: String, source: String, payload: JSON)) {
        let type = message.payload.string("type")
        switch (message.namespace, type) {
        case (Namespace.heartbeat, "PING"):
            Task { try? await send(Namespace.heartbeat, to: message.source, ["type": "PONG"]) }
        case (Namespace.connection, "CLOSE") where message.source == transportID:
            transportID = nil
        case (Namespace.receiver, "RECEIVER_STATUS") where transportID != nil && Self.mediaApp(in: message.payload) == nil:
            // The player was closed on the TV.
            transportID = nil
        case (Namespace.media, "MEDIA_STATUS"):
            noteStatus(message.payload)
        default:
            break
        }
        waiters.deliver(message.payload)
    }

    private func noteStatus(_ payload: JSON) {
        guard let status = (payload["status"] as? [JSON])?.first else { return }
        if let id = status.int("mediaSessionId") { mediaSessionID = id }
        if let length = (status["media"] as? JSON)?["duration"] as? Double, length > 0 { duration = length }
        // At the end the player would stay on screen; closing it takes the TV back to what it showed before.
        if status.string("idleReason") == "FINISHED", let sessionID {
            self.sessionID = nil
            Task { try? await send(Namespace.receiver, to: Self.platform, ["type": "STOP", "sessionId": sessionID, "requestId": 0]) }
        }
    }

    private static func mediaApp(in status: JSON) -> JSON? {
        let apps = (status["status"] as? JSON)?["applications"] as? [JSON] ?? []
        return apps.first { $0.string("appId") == mediaReceiver }
    }

    /// Seconds as H:MM:SS, the form UPnP uses.
    private static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}
