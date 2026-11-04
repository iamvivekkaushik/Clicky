import Foundation
import Security

/// The client certificate Clicky presents to Android TVs. A paired TV remembers it, so one identity serves every
/// Android TV. It's made on first use and kept with the other settings, like the Samsung pairing tokens.
@MainActor
enum AndroidTVIdentity {
    private static let keyDefault = "androidTV.privateKey"
    private static let certificateDefault = "androidTV.certificate"
    private static var loaded: (identity: SecIdentity, certificate: SecCertificate)?

    static func load() throws -> (identity: SecIdentity, certificate: SecCertificate) {
        if let loaded { return loaded }
        let store = Preferences.store
        var key = store.data(forKey: keyDefault).flatMap { data in
            SecKeyCreateWithData(data as CFData, [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil)
        }
        var certificate = store.data(forKey: certificateDefault).flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        if key == nil || certificate == nil {
            let made = try make()
            store.set(made.keyData, forKey: keyDefault)
            store.set(SecCertificateCopyData(made.certificate) as Data, forKey: certificateDefault)
            (key, certificate) = (made.key, made.certificate)
        }
        guard let key, let certificate, let create = identityCreate,
              let identity = create(nil, certificate, key)?.takeRetainedValue() else {
            throw TVError.badResponse("client certificate")
        }
        loaded = (identity, certificate)
        return (identity, certificate)
    }

    /// Modulus and exponent of an RSA public key as unsigned big-endian bytes. Pairing hashes both certificates' keys.
    static func rsaNumbers(_ key: SecKey) -> (modulus: Data, exponent: Data)? {
        guard let der = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        var outer = DERReader(der)
        guard let sequence = outer.next(tag: 0x30) else { return nil }
        var numbers = DERReader(sequence)
        guard let modulus = numbers.next(tag: 0x02), let exponent = numbers.next(tag: 0x02) else { return nil }
        return (Data(modulus.drop { $0 == 0 }), Data(exponent.drop { $0 == 0 }))
    }

    /// Pairs a certificate with a key in memory. It isn't in the public headers; the public route,
    /// SecIdentityCreateWithCertificate, needs both in the keychain, and an ad-hoc signed app would then
    /// ask for keychain access again after every update.
    private typealias IdentityCreate = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?
    private static let identityCreate: IdentityCreate? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecIdentityCreate")
        .map { unsafeBitCast($0, to: IdentityCreate.self) }

    /// A self-signed RSA 2048 certificate, valid for ten years.
    private static func make() throws -> (key: SecKey, keyData: Data, certificate: SecCertificate) {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &error),
              let keyData = SecKeyCopyExternalRepresentation(key, &error) as Data?,
              let publicKey = SecKeyCopyPublicKey(key),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw error?.takeRetainedValue() ?? TVError.badResponse("client key")
        }
        let sha256WithRSA = DER.sequence(DER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]), DER.null)
        let rsaEncryption = DER.sequence(DER.oid([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]), DER.null)
        let name = DER.sequence(DER.set(DER.sequence(DER.oid([0x55, 0x04, 0x03]), DER.utf8(TVController.clientName))))
        let now = Date()
        let tbs = DER.sequence(
            DER.explicit(0, DER.integer(2)),
            DER.integer(Int(now.timeIntervalSince1970)),
            sha256WithRSA,
            name,
            DER.sequence(DER.utcTime(now.addingTimeInterval(-86_400)), DER.utcTime(now.addingTimeInterval(10 * 365 * 86_400))),
            name,
            DER.sequence(rsaEncryption, DER.bitString(publicData))
        )
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &error) as Data? else {
            throw error?.takeRetainedValue() ?? TVError.badResponse("certificate signature")
        }
        let der = DER.sequence(tbs, sha256WithRSA, DER.bitString(signature))
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw TVError.badResponse("certificate") }
        return (key, keyData, certificate)
    }
}

/// DER encoding for the few ASN.1 types an X.509 certificate needs.
private enum DER {
    static let null = Data([0x05, 0x00])

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        if content.count < 0x80 {
            out.append(UInt8(content.count))
        } else {
            let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Array($0) }.drop { $0 == 0 }
            out.append(0x80 | UInt8(length.count))
            out.append(contentsOf: length)
        }
        return out + content
    }

    static func sequence(_ items: Data...) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: Data...) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func explicit(_ number: UInt8, _ content: Data) -> Data { tlv(0xA0 | number, content) }
    static func oid(_ encoded: [UInt8]) -> Data { tlv(0x06, Data(encoded)) }
    static func utf8(_ text: String) -> Data { tlv(0x0C, Data(text.utf8)) }
    static func bitString(_ content: Data) -> Data { tlv(0x03, Data([0]) + content) }

    static func integer(_ value: Int) -> Data {
        var bytes = Array(withUnsafeBytes(of: UInt64(value).bigEndian) { Array($0) }.drop { $0 == 0 })
        if bytes.isEmpty || bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    static func utcTime(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(0x17, Data(formatter.string(from: date).utf8))
    }
}

private struct DERReader {
    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func next(tag: UInt8) -> Data? {
        guard index + 2 <= bytes.count, bytes[index] == tag else { return nil }
        var length = Int(bytes[index + 1])
        index += 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count <= 4, index + count <= bytes.count else { return nil }
            length = bytes[index..<index + count].reduce(0) { $0 << 8 | Int($1) }
            index += count
        }
        guard index + length <= bytes.count else { return nil }
        defer { index += length }
        return Data(bytes[index..<index + length])
    }
}
