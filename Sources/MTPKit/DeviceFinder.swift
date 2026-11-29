import Foundation
import IOKit

/// An attached USB interface that Android names "MTP", not yet opened.
public struct MTPCandidate: Sendable {
    public let id: UInt64
    public let productName: String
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
            result.append(MTPCandidate(id: id, productName: FileName.sanitized(productName(of: service) ?? "Android device")))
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
