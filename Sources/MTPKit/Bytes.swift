import Foundation

/// Little-endian writer for MTP containers and datasets.
struct ByteWriter {
    private(set) var data = Data()

    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { append(v) }
    mutating func u32(_ v: UInt32) { append(v) }

    private mutating func append<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
    }

    /// MTP string: u8 count (including NUL) + UTF-16LE + NUL; empty is a single 0 byte.
    mutating func string(_ s: String) throws {
        guard !s.isEmpty else { u8(0); return }
        let units = Array(s.utf16) + [0]
        guard units.count <= 255 else { throw MTPError.nameTooLong(s) }
        u8(UInt8(units.count))
        units.forEach { u16($0) }
    }
}

/// Bounds-checked little-endian reader for data received from the device.
struct ByteReader {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 { try integer() }
    mutating func u16() throws -> UInt16 { try integer() }
    mutating func u32() throws -> UInt32 { try integer() }
    mutating func u64() throws -> UInt64 { try integer() }

    private mutating func integer<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else {
            throw MTPError.unreadable("Unexpected end of data at byte \(offset)")
        }
        defer { offset += size }
        return bytes[offset..<offset + size].reversed().reduce(0) { $0 << 8 | T($1) }
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw MTPError.unreadable("Unexpected end of data at byte \(offset)") }
        offset += count
    }

    mutating func string() throws -> String {
        let count = Int(try u8())
        guard count > 0 else { return "" }
        var units = try (0..<count).map { _ in try u16() }
        if units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    mutating func u16Array() throws -> [UInt16] { try array { try $0.u16() } }
    mutating func u32Array() throws -> [UInt32] { try array { try $0.u32() } }

    private mutating func array<T: FixedWidthInteger>(_ element: (inout ByteReader) throws -> T) throws -> [T] {
        let count = Int(try u32())
        guard count <= remaining / MemoryLayout<T>.size else {
            throw MTPError.unreadable("Array of \(count) elements exceeds the data")
        }
        return try (0..<count).map { _ in try element(&self) }
    }
}
