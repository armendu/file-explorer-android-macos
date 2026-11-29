import Foundation

public func byteCount(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

public enum MTPError: LocalizedError, Equatable {
    case busy
    case usb(String)
    case malformed(String)
    case unreadable(String)
    case response(UInt16, String)
    case disconnected
    case cancelled
    case nameTooLong(String)
    case invalidName(String)
    case sourceChanged(String)
    case notEnoughSpace(needed: UInt64, available: UInt64)
    case localFile(String)
    case transferInProgress

    public var errorDescription: String? {
        switch self {
        case .busy:
            return "Another app is using the device. Quit apps such as Image Capture, Photos, Android File Transfer or OpenMTP, then try again."
        case .usb(let message): return message
        case .malformed(let message), .unreadable(let message): return "The device sent unexpected data. \(message)"
        case .response(let code, let operation):
            return "The device refused \(operation) (\(MTPError.responseName(code)))."
        case .disconnected: return "The device was disconnected."
        case .cancelled: return "Cancelled."
        case .nameTooLong(let name): return "“\(name)” is too long for the device."
        case .invalidName(let problem): return problem
        case .sourceChanged(let name): return "“\(name)” changed while it was being copied."
        case .localFile(let message): return message
        case .transferInProgress: return "Wait for the current transfer to finish."
        case let .notEnoughSpace(needed, available):
            return "Not enough space on the device: \(byteCount(needed)) needed, \(byteCount(available)) available."
        }
    }

    static func responseName(_ code: UInt16) -> String {
        switch code {
        case 0x2009: return "the item no longer exists"
        case 0x200C: return "the storage is full"
        case 0x200D, 0x200E: return "the storage is read-only"
        case 0x200F: return "access denied"
        case 0x2019: return "the device is busy"
        case 0x201F: return "cancelled"
        default: return "MTP error 0x" + String(code, radix: 16)
        }
    }

    /// Errors after which the USB conversation may be out of step and must be restarted.
    var breaksSession: Bool {
        switch self {
        case .usb, .malformed: return true
        default: return false
        }
    }
}

public struct MTPStorage: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let description: String
    public let capacity: UInt64
    public let freeSpace: UInt64
    public let isRemovable: Bool
    public let isReadOnly: Bool

    public var displayName: String {
        description.isEmpty ? (isRemovable ? "SD card" : "Internal storage") : description
    }

    public var symbolName: String { isRemovable ? "sdcard" : "internaldrive" }
}

public struct MTPObject: Identifiable, Hashable, Sendable {
    public let id: UInt32
    public let storageID: UInt32
    /// Already passed through `FileName.sanitized`.
    public let name: String
    public let isFolder: Bool
    public let size: UInt64
    public let modified: Date?
}
