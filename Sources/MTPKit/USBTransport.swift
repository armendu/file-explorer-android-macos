import Foundation
import IOKit
import IOUSBHost

/// `kIOMessageServiceIsTerminated`; the C macro isn't imported into Swift.
private let serviceTerminatedMessage: UInt32 = 0xE000_0010

final class USBTransport: MTPTransport, @unchecked Sendable {
    private let interface: IOUSBHostInterface
    private let bulkIn: IOUSBHostPipe
    private let bulkOut: IOUSBHostPipe
    let maxPacketSize: Int
    private let readBuffer = NSMutableData(length: mtpChunkSize)!
    private let lock = NSLock()
    private var closed = false

    init(service: io_service_t, onTerminated: @escaping @Sendable () -> Void) throws {
        do {
            interface = try IOUSBHostInterface(
                __ioService: service, options: [], queue: nil,
                interestHandler: { _, message, _ in
                    if message == serviceTerminatedMessage { onTerminated() }
                })
        } catch {
            if (error as NSError).code == Int(kIOReturnExclusiveAccess) { throw MTPError.busy }
            throw MTPError.usb("Could not open the USB interface: \(error.localizedDescription)")
        }

        var inAddress: Int?, outAddress: Int?, outPacket = 512
        var current: UnsafePointer<IOUSBDescriptorHeader>?
        while let ep = IOUSBGetNextEndpointDescriptor(interface.configurationDescriptor, interface.interfaceDescriptor, current) {
            let address = Int(ep.pointee.bEndpointAddress)
            if ep.pointee.bmAttributes & 0x03 == 0x02 {
                if address & 0x80 != 0 {
                    inAddress = inAddress ?? address
                } else if outAddress == nil {
                    outAddress = address
                    outPacket = max(8, Int(UInt16(littleEndian: ep.pointee.wMaxPacketSize) & 0x7FF))
                }
            }
            current = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        do {
            guard let inAddress, let outAddress else { throw MTPError.usb("The MTP interface has no bulk endpoints.") }
            bulkIn = try interface.copyPipe(withAddress: inAddress)
            bulkOut = try interface.copyPipe(withAddress: outAddress)
        } catch {
            interface.destroy()
            throw error as? MTPError ?? MTPError.usb("Could not open USB pipes: \(error.localizedDescription)")
        }
        maxPacketSize = outPacket
    }

    deinit { close() }

    func close() {
        let shouldDestroy = lock.withLock {
            defer { closed = true }
            return !closed
        }
        if shouldDestroy { interface.destroy() }
    }

    func write(_ data: Data) throws {
        try send(NSMutableData(data: data))
    }

    func writeZeroLengthPacket() throws {
        try send(nil)
    }

    private func send(_ buffer: NSMutableData?) throws {
        var sent = 0
        do {
            try bulkOut.__sendIORequest(with: buffer, bytesTransferred: &sent, completionTimeout: 30)
        } catch {
            throw MTPError.usb("USB write failed: \(error.localizedDescription)")
        }
    }

    func read<T>(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> T) throws -> T? {
        readBuffer.length = mtpChunkSize
        var received = 0
        do {
            try bulkIn.__sendIORequest(with: readBuffer, bytesTransferred: &received, completionTimeout: timeout)
        } catch let error as NSError where error.code == Int(kIOReturnTimeout) {
            return nil
        } catch {
            throw MTPError.usb("USB read failed: \(error.localizedDescription)")
        }
        return try body(UnsafeRawBufferPointer(start: readBuffer.bytes, count: received))
    }

    func sendCancelRequest(transactionID: UInt32) throws {
        var payload = ByteWriter()
        payload.u16(0x4001)
        payload.u32(transactionID)
        try control(requestType: 0x21, request: 0x64, data: NSMutableData(data: payload.data))
    }

    func deviceStatus() throws -> UInt16 {
        let data = NSMutableData(length: 32)!
        let received = try control(requestType: 0xA1, request: 0x67, data: data)
        guard received >= 4 else { return 0 }
        var reader = ByteReader((data as Data).prefix(received))
        _ = try reader.u16()
        return try reader.u16()
    }

    func clearStalls() {
        try? bulkIn.clearStall()
        try? bulkOut.clearStall()
    }

    @discardableResult
    private func control(requestType: UInt8, request: UInt8, data: NSMutableData) throws -> Int {
        let setup = IOUSBDeviceRequest(
            bmRequestType: requestType, bRequest: request, wValue: 0,
            wIndex: UInt16(interface.interfaceDescriptor.pointee.bInterfaceNumber),
            wLength: UInt16(data.length))
        var transferred = 0
        do {
            try interface.__send(setup, data: data, bytesTransferred: &transferred, completionTimeout: 5)
        } catch {
            throw MTPError.usb("USB control request failed: \(error.localizedDescription)")
        }
        return transferred
    }
}
