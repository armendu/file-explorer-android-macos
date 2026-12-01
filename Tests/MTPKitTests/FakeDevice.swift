import Foundation
@testable import MTPKit

/// In-memory MTP responder behind the `MTPTransport` interface, with switches for misbehaviour.
final class FakeDevice: MTPTransport, @unchecked Sendable {
    struct Object {
        var parent: UInt32
        var name: String
        var isFolder = false
        var data = Data()
        var reportedSize: UInt32?
        /// The 64-bit size answered when `reportedSize` is 0xFFFFFFFF; the data's length if nil.
        var exactSize: UInt64?
        var modified = "20240305T203631"
    }

    struct Command {
        let op: UInt16
        let tid: UInt32
        let params: [UInt32]
        let data: Data?
    }

    var maxPacketSize = 512
    var objects: [UInt32: Object] = [:]
    var nextHandle: UInt32 = 100
    var storageIDs: [UInt32] = [0x10001]
    var storageAccess: UInt16 = 0
    var freeSpace: UInt64 = 20_000_000_000
    var friendlyName: String? = "Test Tab"
    /// Advertise GetObjectPropList in the device info, as Android does.
    var supportsPropList = true
    var sessionAlreadyOpen = false

    /// Rewrites the transfers sent for a command; return nil to use the normal reply.
    var override: ((Command) -> [Data]?)?
    /// Stops replying to GetObject after this many payload bytes, as if waiting for a cancel.
    var stallObjectAfter: Int?
    var status = MTP.Resp.ok
    var failWritesAfter: Int?
    var blockReadsUntilClosed = false
    var readDelay: TimeInterval = 0
    /// Holds every reply back this long, like a device busy with a slow operation.
    var replyDelay: TimeInterval = 0

    private(set) var commands: [Command] = []
    private(set) var writes: [Data] = []
    private(set) var cancelRequests: [UInt32] = []
    private(set) var closed = false
    private var reads: [Data] = []
    private var pendingCommand: (op: UInt16, tid: UInt32, params: [UInt32])?
    private var pendingData: (expected: Int, data: Data)?
    private let lock = NSRecursiveLock()

    static let dataOutOps: Set<UInt16> = [MTP.Op.sendObjectInfo, MTP.Op.sendObject, MTP.Op.setObjectPropValue]

    func add(_ object: Object) -> UInt32 {
        nextHandle += 1
        objects[nextHandle] = object
        return nextHandle
    }

    // MARK: MTPTransport

    func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        if closed { throw MTPError.usb("closed") }
        if let limit = failWritesAfter, writes.count >= limit { throw MTPError.usb("USB write failed: stall") }
        writes.append(data)
        if var pending = pendingData {
            pending.data.append(data)
            pendingData = pending
            if pending.data.count >= pending.expected { finishDataOut() }
            return
        }
        var reader = ByteReader(data)
        let length = try reader.u32(), type = try reader.u16(), op = try reader.u16(), tid = try reader.u32()
        if type == MTP.Container.command {
            var params: [UInt32] = []
            while reader.remaining >= 4 { params.append(try reader.u32()) }
            if Self.dataOutOps.contains(op) {
                pendingCommand = (op, tid, params)
            } else {
                respond(to: Command(op: op, tid: tid, params: params, data: nil))
            }
        } else if type == MTP.Container.data {
            pendingData = (Int(length) - 12, data.dropFirst(12))
            if data.count - 12 >= Int(length) - 12 { finishDataOut() }
        }
    }

    func writeZeroLengthPacket() throws {
        lock.lock(); defer { lock.unlock() }
        writes.append(Data())
    }

    func read<T>(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? {
        while blockReadsUntilClosed && !lock.withLock({ closed }) { Thread.sleep(forTimeInterval: 0.01) }
        if readDelay > 0 { Thread.sleep(forTimeInterval: readDelay) }
        lock.lock()
        if closed {
            lock.unlock()
            throw MTPError.usb("USB read failed: closed")
        }
        guard !reads.isEmpty else {
            lock.unlock()
            Thread.sleep(forTimeInterval: min(timeout, 0.005))
            return nil
        }
        let next = reads.removeFirst()
        lock.unlock()
        return try next.withUnsafeBytes { try body($0) }
    }

    func sendCancelRequest(transactionID: UInt32) throws {
        lock.lock(); defer { lock.unlock() }
        cancelRequests.append(transactionID)
        reads.removeAll()
        pendingData = nil
        pendingCommand = nil
    }

    func deviceStatus() throws -> UInt16 { status }
    func clearStalls() {}

    func close() {
        lock.lock(); defer { lock.unlock() }
        closed = true
    }

    func enqueue(_ transfers: [Data]) {
        lock.lock(); defer { lock.unlock() }
        reads.append(contentsOf: transfers)
    }

    // MARK: Responder

    private func finishDataOut() {
        guard let command = pendingCommand, let data = pendingData else { return }
        pendingCommand = nil
        pendingData = nil
        respond(to: Command(op: command.op, tid: command.tid, params: command.params, data: data.data.prefix(data.expected)))
    }

    private func respond(to command: Command) {
        commands.append(command)
        let transfers = override?(command) ?? reply(to: command)
        guard replyDelay > 0 else { return reads.append(contentsOf: transfers) }
        DispatchQueue.global().asyncAfter(deadline: .now() + replyDelay) { self.enqueue(transfers) }
    }

    private func reply(to c: Command) -> [Data] {
        let ok = MTP.Resp.ok
        switch c.op {
        case MTP.Op.openSession:
            if sessionAlreadyOpen {
                sessionAlreadyOpen = false
                return [Self.response(MTP.Resp.sessionAlreadyOpen, c.tid)]
            }
            return [Self.response(ok, c.tid)]
        case MTP.Op.closeSession:
            return [Self.response(ok, c.tid)]
        case MTP.Op.getDeviceInfo:
            var w = ByteWriter()
            w.u16(100); w.u32(6); w.u16(100); try! w.string("android.com: 1.0;"); w.u16(0)
            let operations = [MTP.Op.getObjectHandles, MTP.Op.getObjectInfo] + (supportsPropList ? [MTP.Op.getObjectPropList] : [])
            w.u32(UInt32(operations.count)); operations.forEach { w.u16($0) }
            for _ in 0..<4 { w.u32(0) }
            try! w.string("samsung"); try! w.string("SM-X710"); try! w.string("1"); try! w.string("SERIAL")
            return Self.withData(w.data, c)
        case MTP.Op.getDevicePropValue:
            guard let friendlyName else { return [Self.response(0x200A, c.tid)] }
            var w = ByteWriter()
            try! w.string(friendlyName)
            return Self.withData(w.data, c)
        case MTP.Op.getStorageIDs:
            var w = ByteWriter()
            w.u32(UInt32(storageIDs.count)); storageIDs.forEach { w.u32($0) }
            return Self.withData(w.data, c)
        case MTP.Op.getStorageInfo:
            var w = ByteWriter()
            w.u16(0x0003); w.u16(0x0002); w.u16(storageAccess)
            Self.u64(64_000_000_000, into: &w); Self.u64(freeSpace, into: &w); w.u32(0)
            try! w.string("Internal storage"); try! w.string("")
            return Self.withData(w.data, c)
        case MTP.Op.getObjectHandles:
            let parent = c.params[2] == MTP.root ? 0 : c.params[2]
            let handles = objects.filter { $0.value.parent == parent }.keys.sorted()
            var w = ByteWriter()
            w.u32(UInt32(handles.count)); handles.forEach { w.u32($0) }
            return Self.withData(w.data, c)
        case MTP.Op.getObjectInfo:
            guard let object = objects[c.params[0]] else { return [Self.response(MTP.Resp.invalidObjectHandle, c.tid)] }
            return Self.withData(Self.objectInfo(object), c)
        case MTP.Op.getObjectPropValue:
            guard let object = objects[c.params[0]] else { return [Self.response(MTP.Resp.invalidObjectHandle, c.tid)] }
            var w = ByteWriter()
            Self.u64(object.exactSize ?? UInt64(object.data.count), into: &w)
            return Self.withData(w.data, c)
        case MTP.Op.getObject:
            guard let object = objects[c.params[0]] else { return [Self.response(MTP.Resp.invalidObjectHandle, c.tid)] }
            if let limit = stallObjectAfter {
                return Array(Self.dataTransfers(object.data, c, packetSize: maxPacketSize).prefix(1).map { $0.prefix(limit + 12) })
            }
            return Self.withData(object.data, c)
        case MTP.Op.sendObjectInfo:
            var r = ByteReader(c.data ?? Data())
            _ = try? r.u32()
            let format = (try? r.u16()) ?? 0
            _ = try? r.u16(); _ = try? r.u32(); _ = try? r.u16()
            for _ in 0..<7 { _ = try? r.u32() }
            _ = try? r.u16(); _ = try? r.u32(); _ = try? r.u32()
            let name = (try? r.string()) ?? ""
            let parent = c.params[1] == MTP.root ? 0 : c.params[1]
            let handle = add(Object(parent: parent, name: name, isFolder: format == MTP.folderFormat))
            return [Self.response(ok, c.tid, [c.params[0], c.params[1], handle])]
        case MTP.Op.sendObject:
            objects[nextHandle]?.data = c.data ?? Data()
            return [Self.response(ok, c.tid)]
        case MTP.Op.setObjectPropValue:
            var r = ByteReader(c.data ?? Data())
            guard objects[c.params[0]] != nil, c.params[1] == MTP.Prop.objectFileName, let name = try? r.string() else {
                return [Self.response(0x2005, c.tid)]
            }
            objects[c.params[0]]?.name = name
            return [Self.response(ok, c.tid)]
        case MTP.Op.deleteObject:
            objects[c.params[0]] = nil
            return [Self.response(ok, c.tid)]
        case MTP.Op.getObjectPropList:
            return Self.withData(propList(c.params), c)
        default:
            return [Self.response(0x2005, c.tid)]
        }
    }

    /// Like Android: handle 0 is the root's children, any other handle is that object and, at
    /// depth 1, its children; 0xFFFFFFFF asks for every property.
    private func propList(_ params: [UInt32]) -> Data {
        let (handle, property, depth) = (params[0], params[2], params[4])
        var listed = handle == 0 ? [] : [handle].filter { objects[$0] != nil }
        if handle == 0 || depth == 1 { listed += objects.filter { $0.value.parent == handle }.keys.sorted() }
        var w = ByteWriter()
        var count: UInt32 = 0
        var body = ByteWriter()
        for h in listed {
            let o = objects[h]!
            for p in [MTP.Prop.objectFormat, MTP.Prop.objectSize, MTP.Prop.objectFileName, MTP.Prop.dateModified]
            where property == 0xFFFF_FFFF || property == p {
                body.u32(h); body.u16(UInt16(p))
                switch p {
                case MTP.Prop.objectFormat: body.u16(0x0004); body.u16(o.isFolder ? MTP.folderFormat : 0x3000)
                case MTP.Prop.objectSize: body.u16(0x0008); Self.u64(o.exactSize ?? UInt64(o.data.count), into: &body)
                case MTP.Prop.objectFileName: body.u16(0xFFFF); Self.rawString(o.name, into: &body)
                default: body.u16(0xFFFF); Self.rawString(o.modified, into: &body)
                }
                count += 1
            }
        }
        w.u32(count)
        return w.data + body.data
    }

    // MARK: Container builders

    static func response(_ code: UInt16, _ tid: UInt32, _ params: [UInt32] = []) -> Data {
        MTP.container(MTP.Container.response, code, tid, params)
    }

    static func withData(_ payload: Data, _ c: Command) -> [Data] {
        dataTransfers(payload, c) + [response(MTP.Resp.ok, c.tid)]
    }

    /// The data container split as a device would send it: full chunks, then a short one or a ZLP.
    static func dataTransfers(_ payload: Data, _ c: Command, unknownLength: Bool = false, packetSize: Int = 512) -> [Data] {
        let length = unknownLength ? UInt32.max : UInt32(12 + payload.count)
        let whole = MTP.container(MTP.Container.data, c.op, c.tid, length: length) + payload
        var transfers = stride(from: 0, to: whole.count, by: mtpChunkSize).map {
            Data(whole[$0..<min($0 + mtpChunkSize, whole.count)])
        }
        if whole.count % packetSize == 0 { transfers.append(Data()) }
        return transfers
    }

    static func objectInfo(_ o: Object) -> Data {
        var w = ByteWriter()
        w.u32(0x10001)
        w.u16(o.isFolder ? MTP.folderFormat : 0x3000)
        w.u16(0)
        w.u32(o.reportedSize ?? UInt32(o.data.count))
        w.u16(0)
        for _ in 0..<6 { w.u32(0) }
        w.u32(o.parent)
        w.u16(o.isFolder ? 1 : 0)
        w.u32(0); w.u32(0)
        rawString(o.name, into: &w)
        rawString("", into: &w)
        rawString(o.modified, into: &w)
        rawString("", into: &w)
        return w.data
    }

    static func u64(_ value: UInt64, into w: inout ByteWriter) {
        w.u32(UInt32(truncatingIfNeeded: value))
        w.u32(UInt32(value >> 32))
    }

    /// Writes any string, including ones a real encoder would reject.
    static func rawString(_ s: String, into w: inout ByteWriter) {
        let units = Array(s.utf16.prefix(254))
        guard !units.isEmpty else { w.u8(0); return }
        w.u8(UInt8(units.count + 1))
        (units + [0]).forEach { w.u16($0) }
    }
}

extension MTPDevice {
    static func testDevice(_ fake: FakeDevice, onDisconnect: @escaping @Sendable () -> Void = {}) throws -> MTPDevice {
        let device = try MTPDevice(transport: fake, onDisconnect: onDisconnect)
        device.session.replyTimeout = 0.5
        return device
    }
}

/// A device holding `object` at the storage root, and that object as listed by the device.
func listedDevice(_ object: FakeDevice.Object) async throws -> (FakeDevice, MTPDevice, MTPObject) {
    let fake = FakeDevice()
    _ = fake.add(object)
    let device = try MTPDevice.testDevice(fake)
    return (fake, device, try await device.children(storage: 0x10001, parent: nil)[0])
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mtpkit-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
