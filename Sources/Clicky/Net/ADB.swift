import Foundation
import Network
import Security

/// ADB over the network (port 5555), for Android TVs with developer debugging on. Clicky only uses it to grab the
/// screen. The first connection makes the TV ask whether to allow this Mac's key; after "Always allow" it signs in
/// quietly. Messages are a 24-byte little-endian header and a payload.
@MainActor
final class ADBClient {
    private enum Command {
        static let connect: UInt32 = 0x4E58_4E43  // CNXN
        static let auth: UInt32 = 0x4854_5541  // AUTH
        static let open: UInt32 = 0x4E45_504F  // OPEN
        static let okay: UInt32 = 0x5941_4B4F  // OKAY
        static let close: UInt32 = 0x4553_4C43  // CLSE
        static let write: UInt32 = 0x4554_5257  // WRTE
    }

    private enum Auth {
        static let token: UInt32 = 1
        static let signature: UInt32 = 2
        static let publicKey: UInt32 = 3
    }

    /// An app on the TV's home screen, with the name and icon the TV shows for it.
    struct HomeApp {
        let id: String
        let name: String
        let icon: Data?
    }

    private struct Message {
        let command: UInt32
        let arg0: UInt32
        let arg1: UInt32
        let payload: Data
    }

    private static let keyDefault = "androidTV.adbKey"

    let host: String
    private var connection: NWConnection?
    private var nextStream: UInt32 = 1
    private var deadline = Date.distantPast
    /// The largest message the TV takes, from its connect reply.
    private var maxPayload = 4096
    /// The last command in line; commands share the connection, so they take turns.
    private var queue: Task<Void, Never>?
    /// Called when the TV shows its "Allow debugging?" prompt for this Mac's key.
    var onPrompt: (() -> Void)?

    init(host: String) {
        self.host = host
    }

    var isOpen: Bool { connection != nil }

    /// `promptTimeout` is how long to wait for someone to choose Allow on the TV.
    func connect(promptTimeout: TimeInterval = 60) async throws {
        close()
        let key = try Self.key()
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 5555, using: .tcp)
        do {
            try await connection.ready(timeout: 4)
        } catch {
            throw TVError.adbOff
        }
        self.connection = connection
        deadline = Date().addingTimeInterval(8)
        // Moves on when the TV prompts, so whoever is at the TV has time to answer.
        let timer = Task { [weak self] in
            while !Task.isCancelled, let self, Date() < self.deadline { try? await Task.sleep(seconds: 0.5) }
            if !Task.isCancelled, self?.connection === connection { connection.cancel() }
        }
        defer { timer.cancel() }
        var prompted = false
        do {
            try await send(Command.connect, 0x0100_0000, 256 * 1024, Data("host::\0".utf8))
            var signed = false
            while true {
                let message = try await receive()
                switch (message.command, message.arg0) {
                case (Command.connect, _):
                    maxPayload = Int(message.arg1)
                    return
                case (Command.auth, Auth.token) where !signed:
                    // The token stands in for a SHA-1 digest; a key the TV knows signs it.
                    var error: Unmanaged<CFError>?
                    guard let signature = SecKeyCreateSignature(key, .rsaSignatureDigestPKCS1v15SHA1, message.payload as CFData, &error) as Data? else {
                        throw error?.takeRetainedValue() ?? TVError.badResponse("ADB signature")
                    }
                    signed = true
                    try await send(Command.auth, Auth.signature, 0, signature)
                case (Command.auth, Auth.token):
                    // Not a key the TV knows: offer it, and the TV asks on screen.
                    try await send(Command.auth, Auth.publicKey, 0, try Self.publicKeyPayload(key))
                    deadline = Date().addingTimeInterval(promptTimeout)
                    prompted = true
                    onPrompt?()
                default:
                    break
                }
            }
        } catch {
            close()
            // A prompt nobody allowed, or one turned down, ends the connection.
            throw prompted ? TVError.unauthorized : Date() >= deadline ? TVError.timeout : error
        }
    }

    /// Runs a command without a terminal, so binary output arrives unchanged. Commands wait for the one before.
    func run(_ command: String, timeout: TimeInterval = 15) async throws -> Data {
        let previous = queue
        let turn = Task { () async throws -> Data in
            await previous?.value
            return try await self.perform(command, timeout: timeout)
        }
        queue = Task { _ = try? await turn.value }
        return try await turn.value
    }

    /// The apps on the TV's home screen. ADB alone only knows package names, so a small helper (`AndroidHelper`)
    /// goes to the TV first and asks its package manager for the names and icons the TV shows.
    func homeScreenApps() async throws -> [HomeApp] {
        let path = "/data/local/tmp/clicky-apps.dex"
        // Written in base64 pieces that fit in one message, then decoded on the TV.
        let encoded = AndroidHelper.dex
        let size = max(1024, maxPayload - 256)
        var start = encoded.startIndex
        while start < encoded.endIndex {
            let end = encoded.index(start, offsetBy: size, limitedBy: encoded.endIndex) ?? encoded.endIndex
            _ = try await run("echo -n '\(encoded[start..<end])' \(start == encoded.startIndex ? ">" : ">>") \(path).b64")
            start = end
        }
        _ = try await run("base64 -d \(path).b64 > \(path) && rm \(path).b64")
        let output = try await run("CLASSPATH=\(path) app_process / \(AndroidHelper.mainClass)", timeout: 30)
        // One line per app: package, name and base64 PNG icon, tab-separated.
        return String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .newlines) }
            guard fields.count == 3, !fields[0].isEmpty else { return nil }
            return HomeApp(id: fields[0], name: fields[1].isEmpty ? fields[0] : fields[1], icon: Data(base64Encoded: fields[2]))
        }
    }

    private func perform(_ command: String, timeout: TimeInterval) async throws -> Data {
        guard let connection else { throw TVError.notConnected }
        let local = nextStream
        nextStream += 1
        let timer = Task { [weak self] in
            try? await Task.sleep(seconds: timeout)
            if !Task.isCancelled, self?.connection === connection { self?.close() }
        }
        defer { timer.cancel() }
        try await send(Command.open, local, 0, Data("exec:\(command)\0".utf8))
        var output = Data()
        var remote: UInt32 = 0
        while true {
            let message = try await receive()
            guard message.arg1 == local else { continue }
            switch message.command {
            case Command.okay:
                remote = message.arg0
            case Command.write:
                output.append(message.payload)
                try await send(Command.okay, local, message.arg0)
            case Command.close:
                guard remote != 0 else { throw TVError.badResponse("ADB refused \(command)") }
                try? await send(Command.close, local, remote)
                return output
            default:
                break
            }
        }
    }

    func close() {
        connection?.cancel()
        connection = nil
    }

    private func send(_ command: UInt32, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data = Data()) async throws {
        guard let connection else { throw TVError.notConnected }
        var message = Data(capacity: 24 + payload.count)
        let checksum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
        for word in [command, arg0, arg1, UInt32(payload.count), checksum, command ^ 0xFFFF_FFFF] {
            withUnsafeBytes(of: word.littleEndian) { message.append(contentsOf: $0) }
        }
        message.append(payload)
        try await connection.write(message)
    }

    private func receive() async throws -> Message {
        guard let connection else { throw TVError.notConnected }
        let header = [UInt8](try await connection.read(exactly: 24))
        func word(_ index: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(header[index * 4 + $1]) << (8 * $1) }
        }
        let length = Int(word(3))
        guard length <= 1 << 20 else { throw TVError.badResponse("ADB message length") }
        let payload = length > 0 ? try await connection.read(exactly: length) : Data()
        return Message(command: word(0), arg0: word(1), arg1: word(2), payload: payload)
    }

    /// Clicky's ADB key: RSA 2048, made on first use and kept with the other settings.
    private static func key() throws -> SecKey {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        if let data = Preferences.store.data(forKey: keyDefault), let key = SecKeyCreateWithData(data as CFData, attributes, nil) {
            return key
        }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &error),
              let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw error?.takeRetainedValue() ?? TVError.badResponse("ADB key")
        }
        Preferences.store.set(data, forKey: keyDefault)
        return key
    }

    /// Android's own public key format: word count, Montgomery n0inv, modulus and R² mod n as little-endian words,
    /// then the exponent; base64 and a name after it.
    private static func publicKeyPayload(_ key: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key), let numbers = AndroidTVIdentity.rsaNumbers(publicKey),
              numbers.modulus.count <= 256 else { throw TVError.badResponse("ADB public key") }
        let bigEndian = [UInt8](repeating: 0, count: 256 - numbers.modulus.count) + numbers.modulus
        let modulus: [UInt32] = (0..<64).map { word in
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(bigEndian[255 - word * 4 - $1]) << (8 * $1) }
        }
        // -1 / n[0] mod 2^32, by Newton's iteration on the odd low word.
        var inverse = modulus[0]
        for _ in 0..<5 { inverse = inverse &* (2 &- modulus[0] &* inverse) }
        // R² mod n with R = 2^2048: start from 1 and double 4096 times, subtracting n when it overflows.
        var rr = [UInt32](repeating: 0, count: 65)
        rr[0] = 1
        for _ in 0..<4096 {
            var carry: UInt32 = 0
            for index in 0..<65 {
                let next = rr[index] >> 31
                rr[index] = rr[index] << 1 | carry
                carry = next
            }
            if !isLess(rr, than: modulus) { subtract(modulus, from: &rr) }
        }
        var structure = Data()
        func append(_ word: UInt32) { withUnsafeBytes(of: word.littleEndian) { structure.append(contentsOf: $0) } }
        append(64)
        append(0 &- inverse)
        modulus.forEach(append)
        rr.prefix(64).forEach(append)
        append(numbers.exponent.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        return Data((structure.base64EncodedString() + " clicky@mac\0").utf8)
    }

    /// Compares a 65-word number with a 64-word one, both little-endian.
    private static func isLess(_ value: [UInt32], than modulus: [UInt32]) -> Bool {
        if value[64] != 0 { return false }
        for index in (0..<64).reversed() where value[index] != modulus[index] {
            return value[index] < modulus[index]
        }
        return false
    }

    private static func subtract(_ modulus: [UInt32], from value: inout [UInt32]) {
        var borrow: UInt64 = 0
        for index in 0..<65 {
            let subtrahend = UInt64(index < 64 ? modulus[index] : 0) + borrow
            let minuend = UInt64(value[index])
            value[index] = UInt32(truncatingIfNeeded: minuend &- subtrahend)
            borrow = minuend < subtrahend ? 1 : 0
        }
    }
}
