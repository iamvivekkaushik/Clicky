import CryptoKit
import Foundation
import Network
import Security

// The Android TV Remote Service (protocol v2), the one Google's own TV remote app uses. Google TV and most Android TVs
// run it. Pairing on port 6467 shows a code on the TV; typing it here proves this Mac's certificate, which the TV then
// accepts on the remote port 6466. Both carry protobuf messages, each preceded by its length as a varint.

/// One TLS connection to an Android TV, presenting Clicky's client certificate.
@MainActor
final class AndroidTVChannel {
    private final class PeerCertificate: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: SecCertificate?

        var value: SecCertificate? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private let connection: NWConnection
    private let peer = PeerCertificate()

    init(host: String, port: UInt16, identity: SecIdentity) {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        if let local = sec_identity_create(identity) { sec_protocol_options_set_local_identity(options, local) }
        // The TV's certificate is self-signed. Accept it on the LAN and keep it: pairing hashes its public key.
        let peer = peer
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            peer.value = chain?.first
            complete(LocalNetwork.isPrivateIPv4(host))
        }, .global())
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls))
    }

    var serverCertificate: SecCertificate? { peer.value }

    func open(timeout: TimeInterval) async throws {
        do {
            try await connection.ready(timeout: timeout)
        } catch NWError.tls(let status) {
            Debug.log("android tls: \(status)")
            throw TVError.unauthorized
        }
    }

    func send(_ message: ProtoWriter) async throws {
        if Debug.enabled { Debug.log(">> android: \(message.data.map { String(format: "%02x", $0) }.joined())") }
        try await connection.write(ProtoWriter.varint(UInt64(message.data.count)) + message.data)
    }

    func receive() async throws -> ProtoReader {
        var length = 0
        var shift = 0
        while true {
            guard let byte = try await connection.read(exactly: 1).first else { throw TVError.closed }
            length |= Int(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            guard shift < 28 else { throw TVError.badResponse("message length") }
        }
        let data = length == 0 ? Data() : try await connection.read(exactly: length)
        if Debug.enabled { Debug.log("<< android: \(data.map { String(format: "%02x", $0) }.joined())") }
        return ProtoReader(data)
    }

    func close() {
        connection.cancel()
    }
}

/// Pairing: the TV shows a six-character code, and a hash of the code with both certificates proves this Mac.
@MainActor
final class AndroidTVPairing {
    private let channel: AndroidTVChannel
    private let certificate: SecCertificate

    init(host: String) throws {
        let identity = try AndroidTVIdentity.load()
        certificate = identity.certificate
        channel = AndroidTVChannel(host: host, port: 6467, identity: identity.identity)
    }

    /// Returns once the TV shows the code.
    func begin(clientName: String) async throws {
        try await channel.open(timeout: 6)
        var request = ProtoWriter()
        request.string(1, "atvremote")
        request.string(2, clientName)
        try await exchange(10, request, reply: 11)
        // Hexadecimal, six symbols; this Mac is the side that types the code in.
        var encoding = ProtoWriter()
        encoding.int(1, 3)
        encoding.int(2, 6)
        var options = ProtoWriter()
        options.message(1, encoding)
        options.int(3, 1)
        try await exchange(20, options, reply: 20)
        var configuration = ProtoWriter()
        configuration.message(1, encoding)
        configuration.int(2, 1)
        try await exchange(30, configuration, reply: 31)
    }

    /// A code that doesn't match throws `TVError.wrongCode` before anything is sent, so the TV keeps showing it.
    func finish(code: String) async throws {
        let code = code.filter { !$0.isWhitespace }.uppercased()
        guard code.count == 6, let digits = Data(hex: code) else { throw TVError.wrongCode }
        guard let client = SecCertificateCopyKey(certificate).flatMap(AndroidTVIdentity.rsaNumbers),
              let server = channel.serverCertificate.flatMap(SecCertificateCopyKey).flatMap(AndroidTVIdentity.rsaNumbers) else {
            throw TVError.badResponse("TV certificate")
        }
        var hash = SHA256()
        for part in [client.modulus, client.exponent, server.modulus, server.exponent, digits.dropFirst()] {
            hash.update(data: part)
        }
        let secret = Data(hash.finalize())
        // The code's first byte is a checksum: the first byte of the hash.
        guard secret.first == digits.first else { throw TVError.wrongCode }
        var message = ProtoWriter()
        message.bytes(1, secret)
        try await exchange(40, message, reply: 41)
    }

    func close() {
        channel.close()
    }

    private func exchange(_ field: Int, _ body: ProtoWriter, reply: Int) async throws {
        var message = ProtoWriter()
        message.int(1, 2)
        message.int(2, 200)
        message.message(field, body)
        try await channel.send(message)
        let answer = try await channel.receive()
        guard answer.int(2) == 200, answer.has(reply) else {
            throw TVError.badResponse("pairing status \(answer.int(2) ?? 0)")
        }
    }
}

/// The remote connection. The TV pushes its power state, volume and the app in front; keys and app links go back.
@MainActor
final class AndroidTVRemote {
    struct Volume: Equatable {
        var level: Int
        var max: Int
        var muted: Bool
    }

    /// Keys, text input, power, volume and app links; what the TV then reports depends on these.
    private static let features = 1 | 2 | 4 | 32 | 64 | 512

    private let channel: AndroidTVChannel
    private(set) var isOn: Bool?
    private(set) var volume: Volume?
    /// Package name of the app in front, such as `com.netflix.ninja`.
    private(set) var currentApp: String?
    private(set) var vendor: String?
    private(set) var model: String?
    /// The TV numbers its text fields and edits; text sent back has to quote both.
    private var imeCounter = 0
    private var fieldCounter = 0
    private var lastHeard = Date()
    private var reader: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var isClosed = false

    var onChange: (() -> Void)?
    var onKeyboardChange: ((Bool) -> Void)?
    var onClose: (() -> Void)?

    init(host: String) throws {
        channel = AndroidTVChannel(host: host, port: 6466, identity: try AndroidTVIdentity.load().identity)
    }

    func connect(timeout: TimeInterval) async throws {
        try await channel.open(timeout: timeout)
        // A TV that doesn't know the certificate may finish the handshake and hang up right after, so only its
        // first message shows the connection was accepted.
        let started = Date()
        let timer = Task { [channel] in
            try? await Task.sleep(seconds: timeout)
            if !Task.isCancelled { channel.close() }
        }
        defer { timer.cancel() }
        let first: ProtoReader
        do {
            first = try await channel.receive()
        } catch {
            channel.close()
            throw Date().timeIntervalSince(started) < timeout ? TVError.unauthorized : TVError.timeout
        }
        handle(first)
        reader = Task { [weak self, channel] in
            while !Task.isCancelled {
                guard let message = try? await channel.receive() else { break }
                self?.handle(message)
            }
            self?.close()
        }
        // The TV pings every few seconds; silence means it went away without closing the connection.
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(seconds: 5)
                guard let self else { return }
                if Date().timeIntervalSince(self.lastHeard) > 20 { return self.close() }
            }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        reader?.cancel()
        watchdog?.cancel()
        channel.close()
        onClose?()
    }

    func key(_ code: Int) async throws {
        var key = ProtoWriter()
        key.int(1, code)
        key.int(2, 3)
        try await send(10, key)
    }

    /// Opens an app link: a deep link like `https://www.netflix.com/title`, or `market://launch?id=<package>`.
    func launch(_ link: String) async throws {
        var request = ProtoWriter()
        request.string(1, link)
        try await send(90, request)
    }

    /// Replaces the text in the field open on the TV.
    func text(_ text: String) async throws {
        var value = ProtoWriter()
        value.int(1, text.count - 1)
        value.int(2, text.count - 1)
        value.string(3, text)
        var edit = ProtoWriter()
        edit.int(1, 1)
        edit.message(2, value)
        var batch = ProtoWriter()
        batch.int(1, imeCounter)
        batch.int(2, fieldCounter)
        batch.message(3, edit)
        try await send(21, batch)
    }

    private func send(_ field: Int, _ body: ProtoWriter) async throws {
        guard !isClosed else { throw TVError.notConnected }
        var message = ProtoWriter()
        message.message(field, body)
        try await channel.send(message)
    }

    private func reply(_ field: Int, _ body: ProtoWriter) {
        Task { try? await send(field, body) }
    }

    private func handle(_ message: ProtoReader) {
        lastHeard = Date()
        if let configure = message.message(1) {
            let device = configure.message(2)
            vendor = device?.string(2)
            model = device?.string(1)
            var info = ProtoWriter()
            info.int(3, 1)
            info.string(4, "1")
            info.string(5, "atvremote")
            info.string(6, "1.0.0")
            var answer = ProtoWriter()
            answer.int(1, Self.features)
            answer.message(2, info)
            reply(1, answer)
        } else if message.has(2) {
            var active = ProtoWriter()
            active.int(1, Self.features)
            reply(2, active)
        } else if let error = message.message(3) {
            Debug.log("android remote error: \(error)")
        } else if let ping = message.message(8) {
            var pong = ProtoWriter()
            pong.int(1, ping.int(1) ?? 0)
            reply(9, pong)
            return
        } else if let inject = message.message(20) {
            if let app = inject.message(1)?.string(12), !app.isEmpty, app != currentApp {
                currentApp = app
                onKeyboardChange?(false)
            }
            if let field = inject.message(2)?.int(1) { fieldCounter = field }
        } else if let edit = message.message(21) {
            imeCounter = edit.int(1) ?? imeCounter
            fieldCounter = edit.int(2) ?? fieldCounter
        } else if let show = message.message(22) {
            if let field = show.message(2)?.int(1) { fieldCounter = field }
            onKeyboardChange?(true)
        } else if let start = message.message(40) {
            isOn = start.bool(1)
        } else if let level = message.message(50) {
            volume = Volume(level: level.int(7) ?? 0, max: level.int(6) ?? 0, muted: level.bool(8))
        } else {
            return
        }
        onChange?()
    }
}

extension RemoteKey {
    /// The Android KeyEvent code for the same button.
    var androidCode: Int {
        switch self {
        case .power: return 26
        case .up: return 19
        case .down: return 20
        case .left: return 21
        case .right: return 22
        case .enter: return 23
        case .back: return 4
        case .home: return 3
        case .menu: return 176
        case .exit: return 111
        case .search: return 84
        case .volumeUp: return 24
        case .volumeDown: return 25
        case .mute: return 164
        case .channelUp: return 166
        case .channelDown: return 167
        case .play: return 126
        case .pause: return 127
        case .stop: return 86
        case .rewind: return 89
        case .fastForward: return 90
        case .source: return 178
        case .info: return 165
        case .guide: return 172
        }
    }

    /// KEYCODE_TV_INPUT_HDMI_1…4.
    static func androidHDMI(_ port: Int) -> Int { 242 + port }
}

enum AndroidTVDiscovery {
    /// Browses Bonjour for the remote service and resolves each TV to its IPv4 address.
    static func scan(timeout: TimeInterval) async -> [DiscoveredTV] {
        let services = await browse(timeout: timeout)
        return await withTaskGroup(of: DiscoveredTV?.self) { group in
            for (name, endpoint) in services {
                group.addTask {
                    guard let host = await resolve(endpoint) else { return nil }
                    return DiscoveredTV(host: host, name: name, model: "Android TV", isFrame: false, kind: .android)
                }
            }
            var found: [DiscoveredTV] = []
            for await tv in group { if let tv { found.append(tv) } }
            return found
        }
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Set<NWBrowser.Result> = []

        var value: Set<NWBrowser.Result> {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private static func browse(timeout: TimeInterval) async -> [(String, NWEndpoint)] {
        let browser = NWBrowser(for: .bonjour(type: "_androidtvremote2._tcp", domain: nil), using: .tcp)
        let results = Results()
        browser.browseResultsChangedHandler = { found, _ in results.value = found }
        browser.start(queue: .global())
        try? await Task.sleep(seconds: timeout)
        browser.cancel()
        return results.value.compactMap { result in
            guard case .service(let name, _, _, _) = result.endpoint else { return nil }
            return (name, result.endpoint)
        }
    }

    /// Bonjour hands out a service name; a plain TCP connection to it reveals the address.
    private static func resolve(_ endpoint: NWEndpoint) async -> String? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        defer { connection.cancel() }
        guard (try? await connection.ready(timeout: 2)) != nil,
              case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint,
              case .ipv4(let address) = host else { return nil }
        return address.rawValue.map(String.init).joined(separator: ".")
    }
}

private extension Data {
    init?(hex: String) {
        var bytes: [UInt8] = []
        var characters = hex.makeIterator()
        while let high = characters.next() {
            guard let low = characters.next(), let byte = UInt8(String([high, low]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes)
    }
}
