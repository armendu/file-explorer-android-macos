import Foundation
import Testing
@testable import MTPKit

@Suite struct SessionTests {
    @Test func opensSessionAndReadsName() throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        #expect(device.name == "Test Tab")
        #expect(fake.commands.first?.op == MTP.Op.openSession)
    }

    @Test func fallsBackToManufacturerAndModel() throws {
        let fake = FakeDevice()
        fake.friendlyName = nil
        #expect(try MTPDevice.testDevice(fake).name == "Samsung SM-X710")
    }

    @Test func sanitizesHostileDeviceName() throws {
        let fake = FakeDevice()
        fake.friendlyName = "../\u{202E}evil"
        #expect(try MTPDevice.testDevice(fake).name == ".._evil")
    }

    @Test func recoversFromSessionAlreadyOpen() throws {
        let fake = FakeDevice()
        fake.sessionAlreadyOpen = true
        _ = try MTPDevice.testDevice(fake)
        #expect(fake.commands.prefix(3).map(\.op) == [MTP.Op.openSession, MTP.Op.closeSession, MTP.Op.openSession])
    }

    @Test func closeSendsCloseSessionAndReleasesTransport() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        await device.close()
        #expect(fake.commands.last?.op == MTP.Op.closeSession)
        #expect(fake.closed)
        await #expect(throws: MTPError.disconnected) { try await device.storages() }
    }

    @Test func terminationNotifiesOnceAndFailsLaterCalls() async throws {
        let fake = FakeDevice()
        let counter = Counter()
        let device = try MTPDevice.testDevice(fake) { counter.increment() }
        device.markDisconnected()
        device.markDisconnected()
        #expect(counter.count == 1)
        await #expect(throws: MTPError.disconnected) { try await device.children(storage: 0x10001, parent: nil) }
    }
}

@Suite struct BrowsingTests {
    @Test func storagesFilterInvalidIDsAndReportAccess() async throws {
        let fake = FakeDevice()
        fake.storageIDs = [0x10001, 0x20000]
        fake.storageAccess = 1
        let storages = try await MTPDevice.testDevice(fake).storages()
        #expect(storages.map(\.id) == [0x10001])
        #expect(storages[0].isReadOnly)
        #expect(storages[0].displayName == "Internal storage")
    }

    @Test func listingSanitizesNamesAndDeduplicates() async throws {
        let fake = FakeDevice()
        let dots = fake.add(.init(parent: 0, name: "..", isFolder: true))
        _ = fake.add(.init(parent: 0, name: "a/b\u{0}.txt"))
        _ = fake.add(.init(parent: 0, name: "photo\u{202E}gpj.command"))
        fake.override = { c in
            guard c.op == MTP.Op.getObjectHandles else { return nil }
            var w = ByteWriter()
            w.u32(4); [dots, dots, 102, 103].forEach { w.u32($0) }
            return FakeDevice.withData(w.data, c)
        }
        let names = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil).map(\.name)
        #expect(names == ["Untitled", "a_b.txt", "photogpj.command"])
    }

    @Test func skipsVanishedObjectsButSurfacesOtherErrors() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "kept.txt"))
        fake.override = { c in
            guard c.op == MTP.Op.getObjectHandles else { return nil }
            var w = ByteWriter()
            w.u32(2); w.u32(101); w.u32(999)
            return FakeDevice.withData(w.data, c)
        }
        let device = try MTPDevice.testDevice(fake)
        #expect(try await device.children(storage: 0x10001, parent: nil).map(\.name) == ["kept.txt"])

        fake.override = { c in c.op == MTP.Op.getObjectInfo ? [FakeDevice.response(0x2002, c.tid)] : nil }
        await #expect(throws: MTPError.response(0x2002, "GetObjectInfo")) {
            try await device.children(storage: 0x10001, parent: nil)
        }
        #expect(!device.isDisconnected)
    }

    @Test func largeFileSizeComesFromObjectProperty() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "big.mp4", data: Data(count: 10), reportedSize: 0xFFFF_FFFF))
        let items = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil)
        #expect(items.first?.size == 10)
    }

    @Test func ignoresStaleResponsesAndEvents() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in
            guard c.op == MTP.Op.getStorageIDs else { return nil }
            var w = ByteWriter()
            w.u32(1); w.u32(0x10001)
            return [FakeDevice.response(0x2001, c.tid - 1), MTP.container(4, 0x400A, c.tid, [1])]
                + FakeDevice.withData(w.data, c)
        }
        #expect(try await device.storages().count == 1)
    }
}

@Suite struct HostileDeviceTests {
    private func expectSessionBroken(_ body: (FakeDevice) -> ((FakeDevice.Command) -> [Data]?)) async throws {
        let fake = FakeDevice()
        let counter = Counter()
        let device = try MTPDevice.testDevice(fake) { counter.increment() }
        fake.override = body(fake)
        await #expect(throws: MTPError.self) { try await device.storages() }
        #expect(device.isDisconnected)
        #expect(counter.count == 1)
    }

    @Test func shortHeaderBreaksSession() async throws {
        try await expectSessionBroken { _ in { _ in [Data([1, 2, 3])] } }
    }

    @Test func hugeArrayCountFailsWithoutBreakingSession() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in
            guard c.op == MTP.Op.getStorageIDs else { return nil }
            var w = ByteWriter()
            w.u32(0x7FFF_FFFF)
            return FakeDevice.withData(w.data, c)
        }
        await #expect(throws: MTPError.self) { try await device.storages() }
        fake.override = nil
        #expect(try await device.storages().count == 1)
    }

    @Test func lyingDataLengthTimesOutInsteadOfHanging() async throws {
        try await expectSessionBroken { _ in { c in
            [MTP.container(MTP.Container.data, c.op, c.tid, length: 5000) + Data(count: 10),
             FakeDevice.response(0x2001, c.tid)]
        } }
    }

    @Test func silentDeviceTimesOut() async throws {
        try await expectSessionBroken { _ in { _ in [] } }
    }

    @Test func unreadableStorageIsSkipped() async throws {
        let fake = FakeDevice()
        fake.storageIDs = [0x10001, 0x20001]
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in
            c.op == MTP.Op.getStorageInfo && c.params[0] == 0x20001 ? FakeDevice.withData(Data([3, 0]), c) : nil
        }
        #expect(try await device.storages().map(\.id) == [0x10001])
        #expect(!device.isDisconnected)
    }

    @Test func unreadableObjectIsLeftOutOfTheListing() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "good.txt"))
        let bad = fake.add(.init(parent: 0, name: "bad.txt"))
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in
            c.op == MTP.Op.getObjectInfo && c.params[0] == bad ? FakeDevice.withData(Data([1, 2, 3]), c) : nil
        }
        #expect(try await device.children(storage: 0x10001, parent: nil).map(\.name) == ["good.txt"])
        #expect(!device.isDisconnected)
    }

    @Test func slowDeleteIsWaitedFor() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "DCIM", isFolder: true))
        fake.replyDelay = 0.8
        try await device.delete(object)
        #expect(fake.objects.isEmpty)
        #expect(!device.isDisconnected)
    }

    @Test func slowReplyToAnOrdinaryRequestTimesOut() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.replyDelay = 0.8
        await #expect(throws: MTPError.usb("The device took too long to respond.")) { try await device.storages() }
        #expect(device.isDisconnected)
    }

    @Test func openSessionUsesTransactionZero() throws {
        let fake = FakeDevice()
        _ = try MTPDevice.testDevice(fake)
        #expect(fake.commands.first?.op == MTP.Op.openSession)
        #expect(fake.commands.first?.tid == 0)
        #expect(fake.commands.dropFirst().first?.tid == 1)
    }

    @Test func handlelessSendObjectInfoIsRejected() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in c.op == MTP.Op.sendObjectInfo ? [FakeDevice.response(0x2001, c.tid)] : nil }
        await #expect(throws: MTPError.self) { try await device.makeFolder("x", storage: 0x10001, parent: nil) }
    }
}

@Suite struct DownloadTests {
    private func roundTrip(size: Int) async throws {
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "f.bin", data: bytes))
        let destination = try temporaryFolder().appendingPathComponent("f.bin")
        try await device.download(object, to: destination) { _ in true }
        #expect(try Data(contentsOf: destination) == bytes)
        let attributes = try destination.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(attributes.quarantineProperties != nil)
        #expect(try await device.storages().count == 1)
    }

    @Test func fileIsQuarantinedBeforeAnyDataLands() async throws {
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "f.bin", data: Data(count: 100)))
        let destination = try temporaryFolder().appendingPathComponent("f.bin")
        let quarantined = OnceFlag()
        try await device.download(object, to: destination) { _ in
            if (try? destination.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil {
                _ = quarantined.set()
            }
            return true
        }
        #expect(quarantined.isSet)
    }

    @Test(arguments: [0, 1, 500, 512 - 12, mtpChunkSize - 12, mtpChunkSize, 2 * mtpChunkSize + 777])
    func contentSurvivesEveryBoundary(size: Int) async throws {
        try await roundTrip(size: size)
    }

    @Test func cancelStopsTheDeviceAndKeepsTheSessionUsable() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "movie.mp4", data: Data(count: 3 * mtpChunkSize)))
        let destination = try temporaryFolder().appendingPathComponent("movie.mp4")
        fake.stallObjectAfter = 4096
        await #expect(throws: MTPError.cancelled) {
            try await device.download(object, to: destination) { $0 < 4096 }
        }
        #expect(fake.cancelRequests.count == 1)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(!device.isDisconnected)
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 1)
    }

    @Test func refusedDownloadLeavesNoFile() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let ghost = MTPObject(id: 999, storageID: 0x10001, name: "ghost.txt", isFolder: false, size: 1, modified: nil)
        let destination = try temporaryFolder().appendingPathComponent("ghost.txt")
        await #expect(throws: MTPError.self) { try await device.download(ghost, to: destination) { _ in true } }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func unwritableDestinationFailsCleanly() async throws {
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "f.txt", data: Data("x".utf8)))
        let destination = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/f.txt")
        await #expect(throws: MTPError.self) { try await device.download(object, to: destination) { _ in true } }
        #expect(!device.isDisconnected)
    }

    @Test func unknownLengthDataPhase() async throws {
        let bytes = Data(repeating: 7, count: 3000)
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "f", data: bytes))
        fake.override = { c in
            c.op == MTP.Op.getObject
                ? FakeDevice.dataTransfers(bytes, c, unknownLength: true) + [FakeDevice.response(0x2001, c.tid)]
                : nil
        }
        let destination = try temporaryFolder().appendingPathComponent("f")
        try await device.download(object, to: destination) { _ in true }
        #expect(try Data(contentsOf: destination) == bytes)
    }
}

@Suite struct UploadTests {
    private func file(_ bytes: Data) throws -> URL {
        let url = try temporaryFolder().appendingPathComponent("upload.bin")
        try bytes.write(to: url)
        return url
    }

    @Test(arguments: [0, 1, 500, 512 - 12, mtpChunkSize - 12, 2 * mtpChunkSize + 3])
    func uploadedBytesArriveIntact(size: Int) async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        let created = try await device.upload(try file(bytes), as: "copy.bin", storage: 0x10001, parent: nil) { _ in true }
        #expect(created.name == "copy.bin")
        #expect(fake.objects[created.id]?.data == bytes)
        let info = fake.commands.first { $0.op == MTP.Op.sendObjectInfo }
        #expect(info?.params == [0x10001, MTP.root])
        #expect(fake.writes.contains(Data()) == ((12 + size) % 512 == 0))
    }

    @Test func folderIsCreatedAsAssociation() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let folder = try await device.makeFolder("New", storage: 0x10001, parent: nil)
        #expect(folder.isFolder)
        let child = try await device.makeFolder("Inner", storage: 0x10001, parent: folder.id)
        #expect(fake.objects[child.id]?.parent == folder.id)
    }

    @Test func invalidNamesNeverReachTheDevice() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let before = fake.commands.count
        for name in ["", "..", "a/b", String(repeating: "x", count: 300)] {
            await #expect(throws: MTPError.self) { try await device.makeFolder(name, storage: 0x10001, parent: nil) }
        }
        #expect(fake.commands.count == before)
    }

    @Test func refusedSendObjectDeletesThePlaceholder() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        fake.override = { c in c.op == MTP.Op.sendObject ? [FakeDevice.response(0x200C, c.tid)] : nil }
        await #expect(throws: MTPError.response(0x200C, "copying “x.bin”")) {
            try await device.upload(try file(Data(count: 10)), as: "x.bin", storage: 0x10001, parent: nil) { _ in true }
        }
        #expect(fake.commands.last?.op == MTP.Op.deleteObject)
        #expect(fake.objects.isEmpty)
    }

    @Test func cancelledUploadIsRemovedAndSessionContinues() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let source = try file(Data(count: 3 * mtpChunkSize))
        await #expect(throws: MTPError.cancelled) {
            try await device.upload(source, as: "big.bin", storage: 0x10001, parent: nil) { $0 < UInt64(mtpChunkSize) }
        }
        #expect(fake.cancelRequests.count == 1)
        #expect(fake.objects.isEmpty)
        #expect(try await device.storages().count == 1)
    }

    @Test func missingSourceFailsBeforeTalkingToTheDevice() async throws {
        let fake = FakeDevice()
        let device = try MTPDevice.testDevice(fake)
        let before = fake.commands.count
        await #expect(throws: (any Error).self) {
            try await device.upload(URL(fileURLWithPath: "/nonexistent/\(UUID())"), as: "x", storage: 0x10001, parent: nil) { _ in true }
        }
        #expect(fake.commands.count == before)
    }

    @Test func deleteRemovesObject() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "old.txt"))
        let handle = object.id
        try await device.delete(object)
        #expect(fake.objects[handle] == nil)
    }
}

@Suite struct RenameTests {
    @Test func renameSendsTheNewNameAndReturnsFreshInfo() async throws {
        let (_, device, object) = try await listedDevice(.init(parent: 0, name: "a.txt", data: Data(count: 3)))
        let renamed = try await device.rename(object, to: "Ünï b.txt")
        #expect(renamed.id == object.id)
        #expect(renamed.name == "Ünï b.txt")
        #expect(renamed.size == 3)
    }

    @Test(arguments: ["", "a/b", "..", String(repeating: "x", count: 255), "a\u{202E}b"])
    func invalidNamesNeverReachTheDevice(name: String) async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "a.txt"))
        let before = fake.commands.count
        await #expect(throws: MTPError.self) { try await device.rename(object, to: name) }
        #expect(fake.commands.count == before)
        #expect(!device.isDisconnected)
    }

    @Test func refusedRenameKeepsTheSession() async throws {
        let (fake, device, object) = try await listedDevice(.init(parent: 0, name: "a.txt"))
        fake.override = { c in c.op == MTP.Op.setObjectPropValue ? [FakeDevice.response(0x200D, c.tid)] : nil }
        await #expect(throws: MTPError.response(0x200D, "renaming “a.txt”")) { try await device.rename(object, to: "b.txt") }
        #expect(try await device.storages().count == 1)
    }
}

@Suite struct PropListTests {
    private func folder(_ fake: FakeDevice, files: Int) -> [UInt32] {
        (0..<files).map { fake.add(.init(parent: 0, name: "IMG_\($0).jpg", data: Data(repeating: 1, count: $0))) }
    }

    private func count(_ fake: FakeDevice, _ op: UInt16) -> Int { fake.commands.filter { $0.op == op }.count }

    @Test func aBigFolderTakesFourListsNotOneRequestPerItem() async throws {
        let fake = FakeDevice()
        let ids = folder(fake, files: 300)
        _ = fake.add(.init(parent: 0, name: "Camera", isFolder: true))
        let device = try MTPDevice.testDevice(fake)
        let listed = try await device.children(storage: 0x10001, parent: nil)
        #expect(listed.count == 301)
        #expect(count(fake, MTP.Op.getObjectPropList) == 4)
        #expect(count(fake, MTP.Op.getObjectInfo) == 0)
        let file = try #require(listed.first { $0.id == ids[7] })
        #expect(file.name == "IMG_7.jpg" && file.size == 7 && !file.isFolder && file.modified != nil)
        #expect(listed.first { $0.name == "Camera" }?.isFolder == true)
    }

    @Test func listsMatchAskingItemByItem() async throws {
        let fake = FakeDevice()
        _ = folder(fake, files: 10)
        _ = fake.add(.init(parent: 0, name: "big.mkv", data: Data("x".utf8), reportedSize: 0xFFFF_FFFF, exactSize: 5 << 32))
        _ = fake.add(.init(parent: 0, name: "a/b:c\u{202E}.txt"))
        let fast = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil)
        fake.supportsPropList = false
        let slow = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil)
        #expect(fast == slow)
        #expect(fast.first { $0.name == "big.mkv" }?.size == 5 << 32)
    }

    @Test func subfoldersLeaveOutTheFolderItself() async throws {
        let fake = FakeDevice()
        let dcim = fake.add(.init(parent: 0, name: "DCIM", isFolder: true))
        for n in 0..<6 { _ = fake.add(.init(parent: dcim, name: "\(n).jpg")) }
        let listed = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: dcim)
        #expect(listed.map(\.name).sorted() == (0..<6).map { "\($0).jpg" })
    }

    @Test func refusedListsFallBackAndAreNotAskedAgain() async throws {
        let fake = FakeDevice()
        _ = folder(fake, files: 8)
        fake.override = { $0.op == MTP.Op.getObjectPropList ? [FakeDevice.response(0x2005, $0.tid)] : nil }
        let device = try MTPDevice.testDevice(fake)
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 8)
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 8)
        #expect(count(fake, MTP.Op.getObjectPropList) == 1)
        #expect(count(fake, MTP.Op.getObjectInfo) == 16)
    }

    /// A device that ignores "depth 1" can answer with everything it holds. That must cost the
    /// fast path, not the session, or every visit to the folder would disconnect the phone.
    @Test func anOversizedListFallsBackWithoutBreakingTheSession() async throws {
        let fake = FakeDevice()
        _ = folder(fake, files: 300)
        let device = try MTPDevice.testDevice(fake)
        device.propListBytes = 1000
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 300)
        #expect(!device.isDisconnected)
        #expect(count(fake, MTP.Op.getObjectPropList) == 1)
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 300)
        #expect(count(fake, MTP.Op.getObjectPropList) == 1)
    }

    @Test(arguments: [
        Data([0xFF, 0xFF, 0xFF, 0x7F]),                                   // a count far past the data
        Data([1, 0, 0, 0, 101, 0, 0, 0, 0x02, 0xDC, 0x34, 0x12, 0, 0]),   // an unknown data type
        Data([1, 0, 0, 0, 101, 0, 0, 0, 0x07, 0xDC, 0xFF, 0xFF, 40]),     // a string cut short
        Data([1, 0, 0, 0, 101, 0, 0, 0, 0x07, 0xDC, 0x06, 0x40, 0xFF, 0xFF, 0xFF, 0x0F]), // an array past the data
    ])
    func unreadableListsFallBackWithoutBreakingTheSession(reply: Data) async throws {
        let fake = FakeDevice()
        _ = folder(fake, files: 8)
        fake.override = { $0.op == MTP.Op.getObjectPropList ? FakeDevice.withData(reply, $0) : nil }
        let device = try MTPDevice.testDevice(fake)
        #expect(try await device.children(storage: 0x10001, parent: nil).count == 8)
        #expect(!device.isDisconnected)
    }

    @Test func itemsTheListsMissAreAskedForOneByOne() async throws {
        let fake = FakeDevice()
        let ids = folder(fake, files: 8)
        // Names for every item but the first, and an entry for an item that isn't in the folder.
        fake.override = { c in
            guard c.op == MTP.Op.getObjectPropList, c.params[2] == MTP.Prop.objectFileName else { return nil }
            var w = ByteWriter()
            w.u32(UInt32(ids.count))
            for h in ids.dropFirst() + [9999] {
                w.u32(h); w.u16(UInt16(MTP.Prop.objectFileName)); w.u16(0xFFFF); try! w.string("n\(h)")
            }
            return FakeDevice.withData(w.data, c)
        }
        let listed = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil)
        #expect(listed.count == 8)
        #expect(listed.first { $0.id == ids[0] }?.name == "IMG_0.jpg")
        #expect(listed.first { $0.id == ids[1] }?.name == "n\(ids[1])")
        #expect(!listed.contains { $0.id == 9999 })
        #expect(count(fake, MTP.Op.getObjectInfo) == 1)
    }

    @Test func smallFoldersAskItemByItem() async throws {
        let fake = FakeDevice()
        _ = folder(fake, files: 3)
        _ = try await MTPDevice.testDevice(fake).children(storage: 0x10001, parent: nil)
        #expect(count(fake, MTP.Op.getObjectPropList) == 0)
    }
}
