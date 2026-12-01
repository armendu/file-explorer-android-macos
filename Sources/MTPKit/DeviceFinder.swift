import Foundation
import IOKit

/// An attached USB interface that Android names "MTP", not yet opened.
public struct MTPCandidate: Sendable {
    public let id: UInt64
    public let productName: String
    /// The process that has the interface open already, if another one does; opening it would fail.
    public let holder: String?
}

/// An Android device attached in a USB mode with no file transfer, such as webcam or tethering.
public struct UnsharedAndroid: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        case webcam, tethering, midi, noDataTransfer
    }

    public let productName: String
    public let mode: Mode
}

/// What the registry says about one interface; the device wrote all of it.
struct USBInterfaceInfo: Equatable {
    var name: String?
    var interfaceClass: Int
    var subclass: Int
    var interfaceProtocol: Int
}

public enum MTPDeviceFinder {
    /// Only interfaces named "MTP": generic Still Image ones belong to cameras and iPhones, which Photos may be using.
    public static func candidates() -> [MTPCandidate] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [MTPCandidate] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let interfaceName: String? = property(service, "USB Interface Name") ?? property(service, "kUSBString")
            guard interfaceName?.uppercased() == "MTP" else { continue }
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(service, &id)
            result.append(MTPCandidate(id: id, productName: FileName.sanitized(productName(of: service) ?? "Android device"),
                                       holder: holder(property(service, "UsbExclusiveOwner"))))
        }
        return result
    }

    /// The process name from macOS's "pid 59174, ptpcamerad", unless it's this process.
    static func holder(_ owner: String?, ownPID: Int32 = ProcessInfo.processInfo.processIdentifier) -> String? {
        guard let owner, let comma = owner.firstIndex(of: ",") else { return nil }
        let pid = Int32(owner[..<comma].replacingOccurrences(of: "pid", with: "").trimmingCharacters(in: .whitespaces))
        guard pid != ownPID else { return nil }
        let raw = owner[owner.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? nil : String(FileName.sanitized(raw).prefix(64))
    }

    /// Android devices attached without file transfer, so the welcome screen can say what to change.
    /// Read from the registry only; their interfaces are never opened, and some are held by
    /// UVCAssistant or adb anyway.
    public static func unsharedAndroids() -> [UnsharedAndroid] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }

        var result: [UnsharedAndroid] = []
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            guard let mode = unsharedMode(interfaces(of: device)) else { continue }
            let name: String? = property(device, "USB Product Name") ?? property(device, "kUSBProductString")
            result.append(UnsharedAndroid(productName: FileName.sanitized(name ?? "Android device"), mode: mode))
        }
        return result
    }

    /// Nil unless the interfaces are an Android device's and none of them is MTP. Without USB
    /// debugging, a phone set to "No data transfer" shows no interfaces at all, so that case can't
    /// be told apart from a charger.
    static func unsharedMode(_ interfaces: [USBInterfaceInfo]) -> UnsharedAndroid.Mode? {
        func has(_ c: Int, _ s: Int, _ p: Int? = nil) -> Bool {
            interfaces.contains { $0.interfaceClass == c && $0.subclass == s && (p == nil || $0.interfaceProtocol == p) }
        }
        guard !interfaces.contains(where: { $0.name?.uppercased() == "MTP" }) else { return nil }
        // Android's ADB interface, and the name Android gives its webcam: an iPhone or a camera has neither.
        let adb = has(0xFF, 0x42, 0x01)
        let webcam = interfaces.contains { $0.interfaceClass == 0x0E && $0.name == "Android Webcam" }
        guard adb || webcam else { return nil }
        if has(0x0E, 0x01) { return .webcam }
        if has(0xE0, 0x01, 0x03) || has(0xEF, 0x04, 0x01) || has(0x02, 0x0D) || has(0x02, 0x06) { return .tethering }
        if has(0x01, 0x03) { return .midi }
        return .noDataTransfer
    }

    private static func interfaces(of device: io_service_t) -> [USBInterfaceInfo] {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(children) }
        var result: [USBInterfaceInfo] = []
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            guard IOObjectConformsTo(child, "IOUSBHostInterface") != 0 else { continue }
            func number(_ key: String) -> Int { (property(child, key) as NSNumber?)?.intValue ?? -1 }
            let name: String? = property(child, "USB Interface Name") ?? property(child, "kUSBString")
            result.append(USBInterfaceInfo(name: name,
                                           interfaceClass: number("bInterfaceClass"),
                                           subclass: number("bInterfaceSubClass"),
                                           interfaceProtocol: number("bInterfaceProtocol")))
        }
        return result
    }

    /// Opens the interface and starts a session. Blocking.
    public static func open(_ candidate: MTPCandidate, onDisconnect: @escaping @Sendable () -> Void) throws -> MTPDevice {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(candidate.id))
        guard service != 0 else { throw MTPError.disconnected }
        defer { IOObjectRelease(service) }
        let relay = TerminationRelay()
        let transport = try USBTransport(service: service, onTerminated: { relay.fire() })
        let device = try MTPDevice(transport: transport, onDisconnect: onDisconnect)
        relay.attach(device)
        return device
    }

    private static func productName(of interface: io_service_t) -> String? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(interface, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        return property(parent, "USB Product Name") ?? property(parent, "kUSBProductString")
    }

    private static func property<T>(_ entry: io_registry_entry_t, _ key: String) -> T? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
    }
}

/// Forwards USB termination to the device, even if it fires before the device exists.
final class TerminationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private weak var device: MTPDevice?
    private var fired = false

    func fire() {
        let target = lock.withLock {
            fired = true
            return device
        }
        target?.markDisconnected()
    }

    func attach(_ device: MTPDevice) {
        let alreadyFired = lock.withLock {
            self.device = device
            return fired
        }
        if alreadyFired { device.markDisconnected() }
    }
}
