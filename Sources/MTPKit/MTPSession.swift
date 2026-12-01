import Foundation

/// MTP transactions over one transport. Not thread-safe: `MTPDevice` confines it to a serial queue.
final class MTPSession {
    let transport: MTPTransport
    var maxCollectedBytes = 16 << 20
    /// Collected replies must finish within this; streamed ones must deliver data at least this often.
    var replyTimeout: TimeInterval = 60
    var cancelStatusAttempts = 50
    private let isClosed: () -> Bool
    /// The first transaction, OpenSession, gets ID 0 as PTP requires.
    private var transactionID = UInt32.max

    init(transport: MTPTransport, isClosed: @escaping () -> Bool) {
        self.transport = transport
        self.isClosed = isClosed
    }

    struct Response {
        let code: UInt16
        let params: [UInt32]
        var data = Data()

        func checked(_ operation: String) throws -> Response {
            guard code == MTP.Resp.ok else { throw MTPError.response(code, operation) }
            return self
        }
    }

    struct DataOut {
        let length: UInt64
        let read: (Int) throws -> Data
    }

    /// Command → optional data out → data in (collected, or streamed to `sink`) → response.
    func transaction(_ op: UInt16, _ params: [UInt32] = [], dataOut: DataOut? = nil, timeout: TimeInterval? = nil,
                     maxBytes: Int? = nil, sink: ((UnsafeRawBufferPointer) throws -> Void)? = nil) throws -> Response {
        let maxCollectedBytes = maxBytes ?? self.maxCollectedBytes
        if isClosed() { throw MTPError.disconnected }
        transactionID = transactionID == 0xFFFF_FFFE ? 1 : transactionID &+ 1
        let tid = transactionID

        try transport.write(MTP.container(MTP.Container.command, op, tid, params))
        if let dataOut {
            do {
                try sendData(dataOut, op: op, tid: tid)
            } catch let error as MTPError where error.breaksSession {
                throw error
            } catch {
                try recoverFromCancel(tid)
                throw error
            }
        }

        let timeout = timeout ?? replyTimeout
        var deadline = Date().addingTimeInterval(timeout)
        var parser = ContainerParser(transactionID: tid)
        var collected = Data()
        var sinkError: Error?
        while true {
            let response = try transport.read(timeout: 5) { buffer in
                try parser.feed(buffer) { chunk in
                    guard let sink else {
                        guard collected.count + chunk.count <= maxCollectedBytes else {
                            throw MTPError.malformed("The reply is larger than \(maxCollectedBytes >> 20) MB.")
                        }
                        collected.append(contentsOf: chunk)
                        return
                    }
                    guard sinkError == nil else { return }
                    do { try sink(chunk) } catch { sinkError = error }
                    deadline = Date().addingTimeInterval(timeout)
                }
            } ?? nil
            if let sinkError {
                if response == nil { try recoverFromCancel(tid) }
                throw sinkError
            }
            if var response {
                response.data = collected
                return response
            }
            if Date() > deadline { throw MTPError.usb("The device took too long to respond.") }
        }
    }

    private func sendData(_ data: DataOut, op: UInt16, tid: UInt32) throws {
        let total = 12 + data.length
        var buffer = MTP.container(MTP.Container.data, op, tid, length: UInt32(clamping: total))
        var remaining = data.length
        repeat {
            let count = Int(min(UInt64(mtpChunkSize - buffer.count), remaining))
            if count > 0 {
                buffer.append(try data.read(count))
                remaining -= UInt64(count)
            }
            try transport.write(buffer)
            buffer.removeAll(keepingCapacity: true)
        } while remaining > 0
        if total % UInt64(transport.maxPacketSize) == 0 { try transport.writeZeroLengthPacket() }
    }

    /// Stops the device mid-transfer and waits until it accepts commands again.
    private func recoverFromCancel(_ tid: UInt32) throws {
        try transport.sendCancelRequest(transactionID: tid)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, (try? transport.read(timeout: 0.3) { _ in }) != nil {}
        for _ in 0..<cancelStatusAttempts {
            if try transport.deviceStatus() == MTP.Resp.ok {
                transport.clearStalls()
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw MTPError.usb("The device didn’t recover after cancelling.")
    }
}

extension MTPSession.DataOut {
    init(_ data: Data) {
        var offset = 0
        self.init(length: UInt64(data.count)) { count in
            defer { offset += count }
            return data.subdata(in: offset..<offset + count)
        }
    }
}

/// Protocol constants and container encoding.
enum MTP {
    static let root: UInt32 = 0xFFFF_FFFF
    static let folderFormat: UInt16 = 0x3001

    enum Container {
        static let command: UInt16 = 1
        static let data: UInt16 = 2
        static let response: UInt16 = 3
    }

    enum Op {
        static let getDeviceInfo: UInt16 = 0x1001
        static let openSession: UInt16 = 0x1002
        static let closeSession: UInt16 = 0x1003
        static let getStorageIDs: UInt16 = 0x1004
        static let getStorageInfo: UInt16 = 0x1005
        static let getObjectHandles: UInt16 = 0x1007
        static let getObjectInfo: UInt16 = 0x1008
        static let getObject: UInt16 = 0x1009
        static let deleteObject: UInt16 = 0x100B
        static let sendObjectInfo: UInt16 = 0x100C
        static let sendObject: UInt16 = 0x100D
        static let getDevicePropValue: UInt16 = 0x1015
        static let getObjectPropValue: UInt16 = 0x9803
        static let setObjectPropValue: UInt16 = 0x9804
        static let getObjectPropList: UInt16 = 0x9805
    }

    enum Resp {
        static let ok: UInt16 = 0x2001
        static let invalidObjectHandle: UInt16 = 0x2009
        static let sessionAlreadyOpen: UInt16 = 0x201E
    }

    enum Prop {
        static let objectFormat: UInt32 = 0xDC02
        static let objectSize: UInt32 = 0xDC04
        static let objectFileName: UInt32 = 0xDC07
        static let dateModified: UInt32 = 0xDC09
        static let deviceFriendlyName: UInt32 = 0xD402
    }

    static func container(_ type: UInt16, _ op: UInt16, _ tid: UInt32, _ params: [UInt32] = [],
                          length: UInt32? = nil) -> Data {
        var w = ByteWriter()
        w.u32(length ?? UInt32(12 + 4 * params.count))
        w.u16(type)
        w.u16(op)
        w.u32(tid)
        params.forEach { w.u32($0) }
        return w.data
    }

    /// Parses "YYYYMMDDThhmmss[.s][Z|±hhmm]".
    static func parseDate(_ text: String) -> Date? {
        let chars = Array(text)
        guard chars.count >= 15, chars[8] == "T" else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            chars[range].allSatisfy { $0.isASCII && $0.isNumber } ? Int(String(chars[range])) : nil
        }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8),
              let hour = number(9..<11), let minute = number(11..<13), let second = number(13..<15),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61
        else { return nil }

        var rest = chars.dropFirst(15)
        if rest.first == "." { rest = rest.dropFirst().drop(while: \.isNumber) }
        var zone = TimeZone.current
        if rest.first == "Z" {
            zone = TimeZone(secondsFromGMT: 0)!
        } else if let sign = rest.first, sign == "+" || sign == "-", rest.count >= 5,
                  rest.dropFirst().prefix(4).allSatisfy({ $0.isASCII && $0.isNumber }),
                  let hh = Int(String(rest.dropFirst().prefix(2))), let mm = Int(String(rest.dropFirst(3).prefix(2))),
                  let offset = TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hh * 3600 + mm * 60)) {
            zone = offset
        }
        let components = DateComponents(timeZone: zone, year: year, month: month, day: day,
                                        hour: hour, minute: minute, second: second)
        return Calendar(identifier: .gregorian).date(from: components)
    }
}

/// Splits bulk-in transfers into containers, dropping ones from other transactions.
struct ContainerParser {
    private enum Phase {
        case header
        case data(remaining: UInt64, discard: Bool)
        case unknownLength(discard: Bool)
    }

    let transactionID: UInt32
    private var phase = Phase.header

    init(transactionID: UInt32) { self.transactionID = transactionID }

    mutating func feed(_ buffer: UnsafeRawBufferPointer,
                       payload: (UnsafeRawBufferPointer) throws -> Void) throws -> MTPSession.Response? {
        if buffer.isEmpty {
            if case .unknownLength = phase { phase = .header }
            return nil
        }
        var offset = 0
        while offset < buffer.count {
            let rest = UnsafeRawBufferPointer(rebasing: buffer[offset...])
            switch phase {
            case let .data(remaining, discard):
                let count = Int(min(UInt64(rest.count), remaining))
                if !discard { try payload(UnsafeRawBufferPointer(rebasing: rest[0..<count])) }
                offset += count
                phase = remaining == UInt64(count) ? .header : .data(remaining: remaining - UInt64(count), discard: discard)

            case let .unknownLength(discard):
                if !discard { try payload(rest) }
                offset = buffer.count
                if buffer.count < mtpChunkSize { phase = .header }

            case .header:
                guard rest.count >= 12 else { throw MTPError.malformed("Container header of \(rest.count) bytes") }
                var header = ByteReader(Data(rest[0..<12]))
                let length = try header.u32()
                let type = try header.u16()
                let code = try header.u16()
                let isCurrent = try header.u32() == transactionID
                let declared = UInt64(max(length, 12))
                let containerEnd = Int(min(UInt64(rest.count), declared))

                switch type {
                case MTP.Container.data:
                    offset += 12
                    if length == 0xFFFF_FFFF {
                        phase = .unknownLength(discard: !isCurrent)
                    } else if length > 12 {
                        phase = .data(remaining: UInt64(length) - 12, discard: !isCurrent)
                    }
                case MTP.Container.response:
                    guard declared <= UInt64(rest.count) else {
                        throw MTPError.malformed("Response container of \(length) bytes")
                    }
                    var reader = ByteReader(Data(rest[12..<containerEnd]))
                    var params: [UInt32] = []
                    while reader.remaining >= 4 { params.append(try reader.u32()) }
                    offset += containerEnd
                    if isCurrent { return MTPSession.Response(code: code, params: params) }
                default:
                    offset += containerEnd
                    if declared > UInt64(containerEnd) {
                        phase = .data(remaining: declared - UInt64(containerEnd), discard: true)
                    }
                }
            }
        }
        return nil
    }
}
