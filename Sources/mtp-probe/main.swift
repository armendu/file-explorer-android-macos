// End-to-end check against a real device, using scratch folders on the device and in the Mac temp folder.
import Foundation
import MTPKit

struct CheckFailed: Error {}

func check(_ condition: Bool, _ message: String) throws {
    print(condition ? "  ok    \(message)" : "  FAIL  \(message)")
    if !condition { throw CheckFailed() }
}

func run() async throws {
    guard let candidate = MTPDeviceFinder.candidates().first else {
        print("No MTP device. Unlock it and choose File transfer.")
        exit(1)
    }
    let device = try MTPDeviceFinder.open(candidate) { print("  (device disconnected)") }
    print("Device: \(device.name)")
    guard let storage = try await device.storages().first else {
        print("No storage visible. Unlock the device.")
        exit(1)
    }
    print("Storage: \(storage.displayName), \(storage.freeSpace / 1_000_000) MB free")

    let root = try await device.children(storage: storage.id, parent: nil)
    try check(!root.isEmpty, "lists \(root.count) root items")

    let mac = FileManager.default.temporaryDirectory.appendingPathComponent("mtp-probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
    let scratch = try await device.makeFolder("mtp-probe-\(UUID().uuidString.prefix(8))", storage: storage.id, parent: nil)
    do {
        try await exercise(device, storage: storage, scratch: scratch, mac: mac)
    } catch {
        try? await device.delete(scratch)
        try? FileManager.default.removeItem(at: mac)
        throw error
    }
    try FileManager.default.removeItem(at: mac)
    try await device.delete(scratch)
    let cleaned = try await device.children(storage: storage.id, parent: nil)
    try check(!cleaned.contains { $0.id == scratch.id }, "deletes scratch folder recursively")
    await device.close()
    print("All device checks passed.")
    exit(0)
}

func exercise(_ device: MTPDevice, storage: MTPStorage, scratch: MTPObject, mac: URL) async throws {

    for size in [0, 500, 512 - 12, (1 << 20) - 12, 3 * (1 << 20) + 5] {
        let source = mac.appendingPathComponent("up-\(size).bin")
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try bytes.write(to: source)
        let uploaded = try await device.upload(source, as: "file-\(size).bin", storage: storage.id, parent: scratch.id) { _ in true }
        try check(uploaded.size == UInt64(size), "upload \(size) bytes reports size \(uploaded.size)")
        let back = mac.appendingPathComponent("down-\(size).bin")
        try await device.download(uploaded, to: back) { _ in true }
        try check(try Data(contentsOf: back) == bytes, "download \(size) bytes round-trips")
    }

    let names = ["Ünïcødé 📷.txt", ".hidden", "spaces  in  name.txt"]
    for name in names {
        let source = mac.appendingPathComponent("n.txt")
        try Data(name.utf8).write(to: source)
        let uploaded = try await device.upload(source, as: name, storage: storage.id, parent: scratch.id) { _ in true }
        try check(uploaded.name == name, "name survives: \(name)")
    }

    let nested = try await device.makeFolder("nested", storage: storage.id, parent: scratch.id)
    try check(nested.isFolder, "creates nested folder")
    let renamed = try await device.rename(nested, to: "renamed ✓")
    try check(renamed.name == "renamed ✓", "renames a folder")

    let big = mac.appendingPathComponent("big.bin")
    try Data(count: 64 << 20).write(to: big)
    do {
        _ = try await device.upload(big, as: "cancelled.bin", storage: storage.id, parent: scratch.id) { $0 < 4 << 20 }
        try check(false, "upload cancel throws")
    } catch MTPError.cancelled {
        try check(true, "upload cancel throws .cancelled")
    }
    let afterUploadCancel = try await device.children(storage: storage.id, parent: scratch.id)
    try check(!afterUploadCancel.contains { $0.name == "cancelled.bin" }, "cancelled upload removed, session still works")

    let large = try await device.upload(big, as: "large.bin", storage: storage.id, parent: scratch.id) { _ in true }
    let start = Date()
    do {
        try await device.download(large, to: mac.appendingPathComponent("large.bin")) { $0 < 4 << 20 }
        try check(false, "download cancel throws")
    } catch MTPError.cancelled {
        try check(Date().timeIntervalSince(start) < 5, String(format: "download cancel stops early (%.2fs)", Date().timeIntervalSince(start)))
    }
    try check(!FileManager.default.fileExists(atPath: mac.appendingPathComponent("large.bin").path), "partial download removed")
    let afterDownloadCancel = try await device.children(storage: storage.id, parent: scratch.id)
    try check(afterDownloadCancel.count == 5 + names.count + 2, "session usable after download cancel (\(afterDownloadCancel.count) items)")
}

Task {
    do { try await run() } catch {
        print("  FAIL  \(error.localizedDescription)")
        exit(1)
    }
}
RunLoop.main.run()
