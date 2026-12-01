import Foundation
import Testing
@testable import MTPKit

@Suite struct HardeningTests {
    @Test func endlessReplyIsCappedInsteadOfExhaustingMemory() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        device.session.maxCollectedBytes = 2 << 20
        fake.override = { c in
            [MTP.container(MTP.Container.data, c.op, c.tid, length: 0xFFFF_FFFF) + Data(count: mtpChunkSize - 12)]
                + Array(repeating: Data(count: mtpChunkSize), count: 4)
        }
        await #expect(throws: MTPError.self) { try await device.storages() }
        #expect(device.isDisconnected)
    }

    @Test func downloadLargerThanAdvertisedIsStopped() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data(count: 5000), reportedSize: 10))
        let destination = try temporaryFolder().appendingPathComponent("f")
        await #expect(throws: MTPError.sourceChanged("f")) { try await device.download(object, to: destination) { _ in true } }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(fake.cancelRequests.count == 1)
        #expect(try await device.storages().count == 1)
    }

    @Test func downloadNeverOverwritesOrFollowsLinks() async throws {
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data("new".utf8)))
        let folder = try temporaryFolder()
        let existing = folder.appendingPathComponent("existing")
        try Data("keep".utf8).write(to: existing)
        await #expect(throws: MTPError.self) { try await device.download(object, to: existing) { _ in true } }
        #expect(try Data(contentsOf: existing) == Data("keep".utf8))

        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: existing)
        await #expect(throws: MTPError.self) { try await device.download(object, to: link) { _ in true } }
        #expect(try Data(contentsOf: existing) == Data("keep".utf8))
    }

    @Test func cancelOnLastChunkSendsNoCancelRequest() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data(count: 100)))
        fake.override = { c in
            c.op == MTP.Op.getObject
                ? [MTP.container(MTP.Container.data, c.op, c.tid, length: 112) + Data(count: 100) + FakeDevice.response(0x2001, c.tid)]
                : nil
        }
        let destination = try temporaryFolder().appendingPathComponent("f")
        await #expect(throws: MTPError.cancelled) { try await device.download(object, to: destination) { _ in false } }
        #expect(fake.cancelRequests.isEmpty)
        #expect(try await device.storages().count == 1)
    }

    @Test func deviceThatNeverRecoversBreaksTheSession() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data(count: 3 * mtpChunkSize)))
        device.session.cancelStatusAttempts = 2
        fake.status = 0x2019
        fake.stallObjectAfter = 100
        let destination = try temporaryFolder().appendingPathComponent("f")
        await #expect(throws: MTPError.usb("The device didn’t recover after cancelling.")) {
            try await device.download(object, to: destination) { _ in false }
        }
        #expect(device.isDisconnected)
    }

    @Test func sourceShrinkingMidUploadRemovesPlaceholder() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let source = try temporaryFolder().appendingPathComponent("s.bin")
        try Data(count: 3 * mtpChunkSize).write(to: source)
        await #expect(throws: MTPError.sourceChanged("s.bin")) {
            try await device.upload(source, as: "s.bin", storage: 0x10001, parent: nil) { _ in
                try? FileHandle(forWritingTo: source).truncate(atOffset: 10)
                return true
            }
        }
        #expect(fake.objects.isEmpty)
        #expect(!device.isDisconnected)
    }

    @Test func usbFailureDuringUploadSkipsDeleteAndResetsSession() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let source = try temporaryFolder().appendingPathComponent("s.bin")
        try Data(count: 2 * mtpChunkSize).write(to: source)
        fake.failWritesAfter = fake.writes.count + 3
        await #expect(throws: MTPError.self) {
            try await device.upload(source, as: "s.bin", storage: 0x10001, parent: nil) { _ in true }
        }
        #expect(device.isDisconnected)
        #expect(!fake.commands.contains { $0.op == MTP.Op.deleteObject })
    }

    @Test func terminationBeforeAttachIsDelivered() throws {
        let counter = Counter()
        let relay = TerminationRelay()
        relay.fire()
        let device = try MTPDevice.testDevice(FakeDevice()) { counter.increment() }
        relay.attach(device)
        relay.fire()
        #expect(device.isDisconnected)
        #expect(counter.count == 1)
    }

    @Test func closeAbortsStuckRead() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.blockReadsUntilClosed = true
        let stuck = Task { try await device.storages() }
        try await Task.sleep(for: .milliseconds(100))
        let start = Date()
        await device.close()
        #expect(Date().timeIntervalSince(start) < 5)
        await #expect(throws: (any Error).self) { try await stuck.value }
    }
}

@Suite struct StreamingDeadlineTests {
    @Test func staleDataFloodDuringDownloadTimesOut() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data(count: 100)))
        device.session.replyTimeout = 0.05
        fake.readDelay = 0.01
        fake.override = { c in
            c.op == MTP.Op.getObject
                ? Array(repeating: MTP.container(MTP.Container.data, c.op, c.tid &- 1, length: 112) + Data(count: 100), count: 500)
                : nil
        }
        let calls = Counter()
        let start = Date()
        await #expect(throws: MTPError.usb("The device took too long to respond.")) {
            try await device.download(object, to: try temporaryFolder().appendingPathComponent("f")) { _ in
                calls.increment()
                return true
            }
        }
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(calls.count == 0)
    }

    @Test func slowButSteadyDownloadIsNotCutOff() async throws {
        let data = Data((0..<(5 * mtpChunkSize)).map { UInt8(truncatingIfNeeded: $0) })
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: data))
        device.session.replyTimeout = 0.04
        fake.readDelay = 0.01
        let destination = try temporaryFolder().appendingPathComponent("f")
        try await device.download(object, to: destination) { _ in true }
        #expect(try Data(contentsOf: destination) == data)
    }

    @Test func downloadShorterThanAdvertisedIsRejected() async throws {
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: Data(count: 100), reportedSize: 5000))
        let destination = try temporaryFolder().appendingPathComponent("f")
        await #expect(throws: MTPError.sourceChanged("f")) { try await device.download(object, to: destination) { _ in true } }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!device.isDisconnected)
    }
}

@Suite struct UnsharedAndroidTests {
    private func iface(_ name: String?, _ c: Int, _ s: Int, _ p: Int) -> USBInterfaceInfo {
        USBInterfaceInfo(name: name, interfaceClass: c, subclass: s, interfaceProtocol: p)
    }

    private var adb: USBInterfaceInfo { iface("ADB Interface", 0xFF, 0x42, 0x01) }

    /// What a Pixel 6 Pro set to "USB webcam" shows, with USB debugging on.
    @Test func pixelAsWebcam() {
        let pixel = [iface("Android Webcam", 0x0E, 0x01, 0), iface("Video Streaming", 0x0E, 0x02, 1), adb]
        #expect(MTPDeviceFinder.unsharedMode(pixel) == .webcam)
        #expect(MTPDeviceFinder.unsharedMode(Array(pixel.prefix(2))) == .webcam)
    }

    @Test func otherModes() {
        #expect(MTPDeviceFinder.unsharedMode([iface(nil, 0xE0, 0x01, 0x03), iface(nil, 0x0A, 0, 0), adb]) == .tethering)
        #expect(MTPDeviceFinder.unsharedMode([iface(nil, 0x02, 0x0D, 0), adb]) == .tethering)
        #expect(MTPDeviceFinder.unsharedMode([iface(nil, 0x01, 0x01, 0), iface(nil, 0x01, 0x03, 0), adb]) == .midi)
        #expect(MTPDeviceFinder.unsharedMode([adb]) == .noDataTransfer)
    }

    @Test func fileTransferIsNotAHint() {
        #expect(MTPDeviceFinder.unsharedMode([iface("MTP", 0x06, 0x01, 0x01), adb]) == nil)
        #expect(MTPDeviceFinder.unsharedMode([iface("mtp", 0xFF, 0xFF, 0x00)]) == nil)
    }

    /// Without an ADB interface or Android's webcam, it could be an iPhone, a camera or a keyboard.
    @Test func otherDevicesAreIgnored() {
        #expect(MTPDeviceFinder.unsharedMode([]) == nil)
        #expect(MTPDeviceFinder.unsharedMode([iface("PTP", 0x06, 0x01, 0x01), iface(nil, 0xFF, 0xFE, 0x02)]) == nil)
        #expect(MTPDeviceFinder.unsharedMode([iface("FaceTime HD Camera", 0x0E, 0x01, 0)]) == nil)
        #expect(MTPDeviceFinder.unsharedMode([iface(nil, 0x03, 0x01, 0x01)]) == nil)
        #expect(MTPDeviceFinder.unsharedMode([iface("fastboot", 0xFF, 0x42, 0x03)]) == nil)
    }
}

@Suite struct HolderTests {
    @Test func readsTheProcessName() {
        #expect(MTPDeviceFinder.holder("pid 59174, ptpcamerad", ownPID: 1) == "ptpcamerad")
        #expect(MTPDeviceFinder.holder("pid 812, Android File Transfer Agent", ownPID: 1) == "Android File Transfer Agent")
    }

    @Test func thisProcessAndNobodyAreNotHolders() {
        #expect(MTPDeviceFinder.holder(nil) == nil)
        #expect(MTPDeviceFinder.holder("pid 42, AndroidExplorer", ownPID: 42) == nil)
        #expect(MTPDeviceFinder.holder("garbage", ownPID: 1) == nil)
        #expect(MTPDeviceFinder.holder("pid 7, ", ownPID: 1) == nil)
    }

    @Test func namesAreCleanedAndCapped() {
        #expect(MTPDeviceFinder.holder("pid 7, evil\u{202E}/name", ownPID: 1) == "evil_name")
        #expect(MTPDeviceFinder.holder("pid 7, " + String(repeating: "x", count: 500), ownPID: 1)?.count == 64)
    }
}
