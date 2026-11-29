import Foundation

/// An open MTP device. All USB traffic runs on a private serial queue behind an async API.
public final class MTPDevice: @unchecked Sendable {
    public let name: String
    let session: MTPSession

    private let queue = DispatchQueue(label: "mtp.device", qos: .userInitiated)
    private let closed: OnceFlag
    private let onDisconnect: @Sendable () -> Void

    public var isDisconnected: Bool { closed.isSet }

    /// Opens a session. Blocking; call off the main thread.
    init(transport: MTPTransport, onDisconnect: @escaping @Sendable () -> Void) throws {
        let closed = OnceFlag()
        let session = MTPSession(transport: transport, isClosed: { closed.isSet })
        name = try Self.openSession(session)
        self.session = session
        self.closed = closed
        self.onDisconnect = onDisconnect
    }

    // MARK: Lifecycle

    /// Ends the session and releases the USB interface, aborting stuck I/O after 2 seconds.
    public func close() async {
        let transport = session.transport
        let finished = OnceFlag()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if !finished.isSet { transport.close() }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async {
                if !self.isDisconnected { _ = try? self.session.transaction(MTP.Op.closeSession) }
                _ = self.closed.set()
                _ = finished.set()
                transport.close()
                done.resume()
            }
        }
    }

    func markDisconnected() {
        if closed.set() { onDisconnect() }
    }

    private static func openSession(_ session: MTPSession) throws -> String {
        var response = try session.transaction(MTP.Op.openSession, [1])
        if response.code == MTP.Resp.sessionAlreadyOpen {
            _ = try session.transaction(MTP.Op.closeSession)
            response = try session.transaction(MTP.Op.openSession, [1])
        }
        if response.code != MTP.Resp.sessionAlreadyOpen { _ = try response.checked("opening a session") }

        var info = ByteReader(try session.transaction(MTP.Op.getDeviceInfo).checked("GetDeviceInfo").data)
        _ = try info.u16()
        _ = try info.u32()
        _ = try info.u16()
        _ = try info.string()
        _ = try info.u16()
        for _ in 0..<5 { _ = try info.u16Array() }
        let manufacturer = try info.string()
        let model = try info.string()

        let friendly = try optionalValue(session, MTP.Op.getDevicePropValue, [MTP.Prop.deviceFriendlyName]) { try $0.string() }
        let fallback = [manufacturer.prefix(1).uppercased() + manufacturer.dropFirst(), model]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let chosen = [friendly ?? "", fallback].first { !$0.isEmpty } ?? "Android device"
        return FileName.sanitized(chosen)
    }

    // MARK: Browsing

    public func storages() async throws -> [MTPStorage] {
        try await run { session in
            var ids = ByteReader(try session.transaction(MTP.Op.getStorageIDs).checked("GetStorageIDs").data)
            return try ids.u32Array().filter { $0 & 0xFFFF != 0 }.compactMap { id in
                try Self.skippingUnreadable { try Self.storageInfo(session, id) }
            }
        }
    }

    /// Children of `parent` (nil = storage root). Items the device can't describe are left out.
    public func children(storage: UInt32, parent: UInt32?) async throws -> [MTPObject] {
        try await run { session, cancelled in
            var reader = ByteReader(try session.transaction(
                MTP.Op.getObjectHandles, [storage, 0, parent ?? MTP.root]).checked("GetObjectHandles").data)
            var seen = Set<UInt32>()
            var result: [MTPObject] = []
            for handle in try reader.u32Array() where seen.insert(handle).inserted {
                if cancelled.isSet { throw MTPError.cancelled }
                if let object = try Self.skippingUnreadable({ try Self.objectInfo(session, handle) }) {
                    result.append(object)
                }
            }
            return result
        }
    }

    // MARK: Transfers

    /// Streams a file to a new file at `destination`; `progress` returns false to cancel.
    public func download(_ object: MTPObject, to destination: URL,
                         progress: @escaping @Sendable (UInt64) -> Bool) async throws {
        try await run { session in
            let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard descriptor >= 0 else {
                throw MTPError.localFile("Couldn’t create “\(destination.lastPathComponent)”: \(String(cString: strerror(errno))).")
            }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            // Before any data, so a crash or force quit mid-copy can't leave an unquarantined file.
            LocalFiles.markQuarantined(destination)
            do {
                var written: UInt64 = 0
                _ = try session.transaction(MTP.Op.getObject, [object.id]) { chunk in
                    written += UInt64(chunk.count)
                    guard written <= object.size else { throw MTPError.sourceChanged(object.name) }
                    try file.write(contentsOf: Data(chunk))
                    guard progress(written) else { throw MTPError.cancelled }
                }.checked("copying “\(object.name)”")
                guard written == object.size else { throw MTPError.sourceChanged(object.name) }
                try file.close()
            } catch {
                try? file.close()
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            if let date = object.modified {
                try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
            }
        }
    }

    public func upload(_ source: URL, as name: String, storage: UInt32, parent: UInt32?,
                       progress: @escaping @Sendable (UInt64) -> Bool) async throws -> MTPObject {
        try await run { session in
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            try file.seek(toOffset: 0)

            let handle = try Self.sendObjectInfo(session, name: name, isFolder: false, size: size,
                                                 storage: storage, parent: parent)
            do {
                var sent: UInt64 = 0
                let data = MTPSession.DataOut(length: size) { count in
                    guard let chunk = try file.read(upToCount: count), chunk.count == count else {
                        throw MTPError.sourceChanged(name)
                    }
                    sent += UInt64(count)
                    guard progress(sent) else { throw MTPError.cancelled }
                    return chunk
                }
                _ = try session.transaction(MTP.Op.sendObject, dataOut: data).checked("copying “\(name)”")
                guard try file.seekToEnd() == size else { throw MTPError.sourceChanged(name) }
            } catch {
                if (error as? MTPError)?.breaksSession != true {
                    _ = try? session.transaction(MTP.Op.deleteObject, [handle, 0])
                }
                throw error
            }
            return try Self.objectInfo(session, handle)
        }
    }

    public func makeFolder(_ name: String, storage: UInt32, parent: UInt32?) async throws -> MTPObject {
        try await run { session in
            let handle = try Self.sendObjectInfo(session, name: name, isFolder: true, size: 0,
                                                 storage: storage, parent: parent)
            return try Self.objectInfo(session, handle)
        }
    }

    public func rename(_ object: MTPObject, to name: String) async throws -> MTPObject {
        try await run { session in
            var w = ByteWriter()
            try Self.writeName(name, into: &w)
            _ = try session.transaction(MTP.Op.setObjectPropValue, [object.id, MTP.Prop.objectFileName],
                                        dataOut: MTPSession.DataOut(w.data)).checked("renaming “\(object.name)”")
            return try Self.objectInfo(session, object.id)
        }
    }

    public func delete(_ object: MTPObject) async throws {
        try await run { session in
            _ = try session.transaction(MTP.Op.deleteObject, [object.id, 0], timeout: 600)
                .checked("deleting “\(object.name)”")
        }
    }

    // MARK: Datasets

    private static func storageInfo(_ session: MTPSession, _ id: UInt32) throws -> MTPStorage {
        var r = ByteReader(try session.transaction(MTP.Op.getStorageInfo, [id]).checked("GetStorageInfo").data)
        let type = try r.u16()
        _ = try r.u16()
        let access = try r.u16()
        let capacity = try r.u64()
        let free = try r.u64()
        _ = try r.u32()
        let description = try r.string()
        return MTPStorage(id: id, description: description.isEmpty ? "" : FileName.sanitized(description),
                          capacity: capacity, freeSpace: min(free, capacity),
                          isRemovable: type == 0x0002 || type == 0x0004, isReadOnly: access != 0)
    }

    /// Nil for an item that vanished or whose description can't be parsed; other errors still throw.
    private static func skippingUnreadable<T>(_ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch MTPError.unreadable {
            return nil
        } catch let MTPError.response(code, _) where code == MTP.Resp.invalidObjectHandle {
            return nil
        }
    }

    private static func objectInfo(_ session: MTPSession, _ handle: UInt32) throws -> MTPObject {
        var r = ByteReader(try session.transaction(MTP.Op.getObjectInfo, [handle]).checked("GetObjectInfo").data)
        let storage = try r.u32()
        let format = try r.u16()
        _ = try r.u16()
        var size = UInt64(try r.u32())
        _ = try r.u16()
        for _ in 0..<7 { _ = try r.u32() }
        _ = try r.u16()
        _ = try r.u32()
        _ = try r.u32()
        let name = try r.string()
        _ = try r.string()
        let modified = MTP.parseDate(try r.string())

        let isFolder = format == MTP.folderFormat
        if !isFolder, size == 0xFFFF_FFFF,
           let exact = try optionalValue(session, MTP.Op.getObjectPropValue, [handle, MTP.Prop.objectSize], { try $0.u64() }) {
            size = exact
        }
        return MTPObject(id: handle, storageID: storage, name: FileName.sanitized(name),
                         isFolder: isFolder, size: isFolder ? 0 : size, modified: modified)
    }

    private static func sendObjectInfo(_ session: MTPSession, name: String, isFolder: Bool, size: UInt64,
                                       storage: UInt32, parent: UInt32?) throws -> UInt32 {
        var w = ByteWriter()
        w.u32(storage)
        w.u16(isFolder ? MTP.folderFormat : 0x3000)
        w.u16(0)
        w.u32(UInt32(clamping: size))
        w.u16(0)
        for _ in 0..<7 { w.u32(0) }
        w.u16(isFolder ? 1 : 0)
        w.u32(0)
        w.u32(0)
        try writeName(name, into: &w)
        for _ in 0..<3 { try w.string("") }
        let response = try session.transaction(MTP.Op.sendObjectInfo, [storage, parent ?? MTP.root],
                                               dataOut: MTPSession.DataOut(w.data)).checked("creating “\(name)”")
        guard response.params.count >= 3 else { throw MTPError.unreadable("SendObjectInfo returned no handle") }
        return response.params[2]
    }

    private static func writeName(_ name: String, into w: inout ByteWriter) throws {
        if let problem = FileName.deviceNameProblem(name) { throw MTPError.invalidName(problem) }
        try w.string(name)
    }

    /// Nil if the device refuses; throws on transport errors.
    private static func optionalValue<T>(_ session: MTPSession, _ op: UInt16, _ params: [UInt32],
                                         _ read: (inout ByteReader) throws -> T) throws -> T? {
        let response = try session.transaction(op, params)
        guard response.code == MTP.Resp.ok else { return nil }
        var reader = ByteReader(response.data)
        return try? read(&reader)
    }

    private func run<T>(_ work: @escaping @Sendable (MTPSession) throws -> T) async throws -> T {
        try await run { session, _ in try work(session) }
    }

    /// Runs `work` on the USB queue; cancelling the task sets the flag, and skips work that hasn't started.
    private func run<T>(_ work: @escaping @Sendable (MTPSession, OnceFlag) throws -> T) async throws -> T {
        let cancelled = OnceFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if cancelled.isSet { return continuation.resume(throwing: MTPError.cancelled) }
                    self.perform(work, cancelled, continuation)
                }
            }
        } onCancel: {
            _ = cancelled.set()
        }
    }

    private func perform<T>(_ work: (MTPSession, OnceFlag) throws -> T, _ cancelled: OnceFlag,
                            _ continuation: CheckedContinuation<T, Error>) {
        do {
            continuation.resume(returning: try work(session, cancelled))
        } catch let error as MTPError where error.breaksSession {
            let wasDisconnected = isDisconnected
            markDisconnected()
            continuation.resume(throwing: wasDisconnected ? MTPError.disconnected : error)
        } catch {
            continuation.resume(throwing: error)
        }
    }
}

/// A thread-safe flag that can be set once.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    /// True only for the call that set it.
    func set() -> Bool {
        lock.withLock {
            defer { value = true }
            return !value
        }
    }
}
