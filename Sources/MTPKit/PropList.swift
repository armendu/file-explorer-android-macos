import Foundation

/// The dataset a GetObjectPropList returns: a count, then (handle, property, type, value) for each.
enum PropList {
    enum Value: Equatable {
        case integer(UInt64)
        case string(String)
        /// A type that's read past but not used: 128-bit integers and arrays.
        case other
    }

    struct Entry: Equatable {
        let handle: UInt32
        let property: UInt16
        let value: Value
    }

    /// Hands each entry to `each` rather than keeping them, so a reply full of entries for other
    /// items costs no memory. Throws `.unreadable` for anything it can't walk; the count and every
    /// length are checked against what's left, so a hostile count can't loop past the data.
    static func parse(_ data: Data, _ each: (Entry) -> Void) throws {
        var reader = ByteReader(data)
        let count = Int(try reader.u32())
        // The smallest entry is 9 bytes: handle, property, type and a one-byte value.
        guard count <= reader.remaining / 9 else { throw MTPError.unreadable("Property list of \(count) entries exceeds the data") }
        for _ in 0..<count {
            let handle = try reader.u32()
            let property = try reader.u16()
            let type = try reader.u16()
            each(Entry(handle: handle, property: property, value: try value(type, from: &reader)))
        }
    }

    private static func value(_ type: UInt16, from reader: inout ByteReader) throws -> Value {
        switch type {
        case 0x0001, 0x0002: return .integer(UInt64(try reader.u8()))
        case 0x0003, 0x0004: return .integer(UInt64(try reader.u16()))
        case 0x0005, 0x0006: return .integer(UInt64(try reader.u32()))
        case 0x0007, 0x0008: return .integer(try reader.u64())
        case 0x0009, 0x000A:
            try reader.skip(16)
            return .other
        case 0xFFFF: return .string(try reader.string())
        case 0x4001...0x400A:
            let width = [1, 1, 2, 2, 4, 4, 8, 8, 16, 16][Int(type & 0xFF) - 1]
            let count = Int(try reader.u32())
            guard count <= reader.remaining / width else { throw MTPError.unreadable("Array of \(count) elements exceeds the data") }
            try reader.skip(count * width)
            return .other
        default:
            throw MTPError.unreadable("Unknown data type 0x\(String(type, radix: 16))")
        }
    }
}
