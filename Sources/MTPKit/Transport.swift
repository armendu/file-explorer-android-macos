import Foundation

/// Bulk and control access to one MTP interface. Implemented over USB, and by a fake in tests.
protocol MTPTransport: AnyObject, Sendable {
    /// Bulk-out packet size; a transfer that is an exact multiple must be followed by a ZLP.
    var maxPacketSize: Int { get }
    func write(_ data: Data) throws
    func writeZeroLengthPacket() throws
    /// One bulk-in transfer of up to `mtpChunkSize` bytes; nil if nothing arrived within `timeout`.
    func read<T>(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> T) throws -> T?
    /// Still Image class "Cancel Request" for the transaction in progress.
    func sendCancelRequest(transactionID: UInt32) throws
    /// Still Image class "Get Device Status"; returns the PTP response code.
    func deviceStatus() throws -> UInt16
    func clearStalls()
    func close()
}

/// A multiple of every USB packet size, so only the device ends a read early.
let mtpChunkSize = 1 << 20
