import Foundation

/// Just enough protobuf for the Android TV remote protocol: varints, strings, bytes and nested messages.
struct ProtoWriter {
    private(set) var data = Data()

    mutating func int(_ field: Int, _ value: Int) {
        key(field, wire: 0)
        data.append(Self.varint(UInt64(bitPattern: Int64(value))))
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        key(field, wire: 2)
        data.append(Self.varint(UInt64(value.count)))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }

    mutating func message(_ field: Int, _ value: ProtoWriter) { bytes(field, value.data) }

    private mutating func key(_ field: Int, wire: UInt64) {
        data.append(Self.varint(UInt64(field) << 3 | wire))
    }

    static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        repeat {
            let byte = UInt8(value & 0x7F)
            value >>= 7
            out.append(value == 0 ? byte : byte | 0x80)
        } while value != 0
        return out
    }
}

/// A decoded message. Fields left at their default value are absent, as protobuf leaves them out on the wire.
struct ProtoReader {
    private enum Value {
        case varint(UInt64)
        case bytes(Data)
    }

    private var fields: [Int: Value] = [:]

    init(_ data: Data) {
        let bytes = [UInt8](data)
        var index = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < bytes.count, shift < 64 {
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        // Stops at anything malformed; what was read so far stays.
        while index < bytes.count, let key = varint() {
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let value = varint() else { return }
                fields[field] = .varint(value)
            case 1:
                index += 8
            case 2:
                guard let length = varint().map(Int.init), length <= bytes.count - index else { return }
                fields[field] = .bytes(Data(bytes[index..<index + length]))
                index += length
            case 5:
                index += 4
            default:
                return
            }
        }
    }

    func has(_ field: Int) -> Bool { fields[field] != nil }

    func int(_ field: Int) -> Int? {
        guard case .varint(let value) = fields[field] else { return nil }
        return Int(truncatingIfNeeded: Int64(bitPattern: value))
    }

    func bool(_ field: Int) -> Bool { (int(field) ?? 0) != 0 }

    func string(_ field: Int) -> String? {
        guard case .bytes(let value) = fields[field] else { return nil }
        return String(data: value, encoding: .utf8)
    }

    func message(_ field: Int) -> ProtoReader? {
        guard case .bytes(let value) = fields[field] else { return nil }
        return ProtoReader(value)
    }
}
