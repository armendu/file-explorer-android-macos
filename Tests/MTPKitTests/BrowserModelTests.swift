import Foundation
import Testing
@testable import AndroidExplorer
@testable import MTPKit

/// A model attached to `fake`, after its first listing has arrived.
@MainActor
func connectedModel(_ fake: FakeDevice) async throws -> (BrowserModel, MTPDevice) {
    let model = BrowserModel(autoConnect: false)
    let device = try MTPDevice.testDevice(fake) { [weak model] in
        Task { @MainActor in model?.deviceWentAway() }
    }
    await model.attach(device)
    try await waitUntil { !model.rows.isEmpty || model.listError != nil }
    return (model, device)
}

@MainActor
func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

@MainActor @Suite struct ConnectionTests {
    @Test func connectsAndListsSanitizedNames() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "../x", isFolder: true))
        let (model, _) = try await connectedModel(fake)
        guard case .connected = model.state else { Issue.record("not connected"); return }
        #expect(model.rows.map(\.name) == [".._x"])
        #expect(model.visibleRows.isEmpty)
    }

    @Test func disconnectClearsPendingDialogs() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, device) = try await connectedModel(fake)
        model.selection = [handle]
        model.requestDeletion()
        model.beginRename()
        device.markDisconnected()
        try await waitUntil { model.device == nil }
        #expect(model.pendingDeletion == nil)
        #expect(model.namePrompt == nil)
        guard case .waiting = model.state else { Issue.record("state should be waiting"); return }
    }

    @Test func callbackFromAnOldDeviceIsIgnored() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        let old = try MTPDevice.testDevice(FakeDevice())
        old.markDisconnected()
        model.deviceWentAway()
        #expect(model.device != nil)
    }

    @Test func storagesArrivingAfterDisconnectAreDropped() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, device) = try await connectedModel(fake)
        fake.override = { c in
            guard c.op == MTP.Op.getStorageIDs else { return nil }
            device.markDisconnected()
            let handled = DispatchSemaphore(value: 0)
            Task { @MainActor in
                model.deviceWentAway()
                handled.signal()
            }
            handled.wait()
            return nil
        }
        await model.refreshStorages()
        guard case .waiting = model.state else { Issue.record("state should be waiting"); return }
        #expect(model.storages.isEmpty)
    }

    @Test func ejectClosesTheSessionUntilAskedToConnect() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        model.eject()
        guard case .ejected(let name) = model.state else { Issue.record("state should be ejected"); return }
        #expect(name == "Test Tab")
        try await waitUntil { fake.commands.last?.op == MTP.Op.closeSession }
        model.connectAgain()
        guard case .waiting = model.state else { Issue.record("state should be waiting"); return }
    }

    @Test func leavingAFolderCancelsItsListing() async throws {
        let fake = FakeDevice()
        let big = fake.add(.init(parent: 0, name: "Big", isFolder: true))
        for i in 0..<60 { _ = fake.add(.init(parent: big, name: "f\(i)")) }
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.01
        model.open(model.rows[0])
        try await Task.sleep(for: .milliseconds(50))
        model.goBack()
        try await waitUntil { model.rows.map(\.name) == ["Big"] && !model.isLoading }
        let infoRequests = fake.commands.filter { $0.op == MTP.Op.getObjectInfo && $0.params[0] != big }
        #expect(infoRequests.count < 30)
    }
}

@MainActor @Suite struct DeletionTests {
    @Test func confirmedDeletionRemovesEverySelectedItem() async throws {
        let fake = FakeDevice()
        let ids = ["a", "b", "c"].map { fake.add(.init(parent: 0, name: $0)) }
        let (model, _) = try await connectedModel(fake)
        model.selection = Set(ids)
        model.requestDeletion()
        let pending = try #require(model.pendingDeletion)
        model.confirmDeletion(pending)
        #expect(model.pendingDeletion == nil)
        try await waitUntil { model.rows.isEmpty && model.transfer == nil }
        #expect(fake.objects.isEmpty)
    }

    @Test func staleDeletionIsIgnoredOnNewSession() async throws {
        let oldFake = FakeDevice()
        let handle = oldFake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(oldFake)
        model.selection = [handle]
        model.requestDeletion()
        let pending = try #require(model.pendingDeletion)

        let newFake = FakeDevice()
        _ = newFake.add(.init(parent: 0, name: "unrelated.txt"))
        await model.attach(try MTPDevice.testDevice(newFake))
        model.confirmDeletion(pending)
        #expect(model.transfer == nil)
        #expect(!newFake.commands.contains { $0.op == MTP.Op.deleteObject })
        #expect(!oldFake.commands.contains { $0.op == MTP.Op.deleteObject })
    }
}

@MainActor @Suite struct UploadModelTests {
    @Test func nestedFoldersKeepTheirShape() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "existing.txt"))
        let (model, _) = try await connectedModel(fake)
        let top = try temporaryFolder().appendingPathComponent("Top")
        try FileManager.default.createDirectory(at: top.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: top.appendingPathComponent("a.txt"))
        try Data("bb".utf8).write(to: top.appendingPathComponent("Sub/b.txt"))

        model.upload([top])
        try await waitUntil { model.rows.count == 2 && model.transfer == nil }
        #expect(model.alert == nil)
        func handle(_ name: String) -> UInt32? { fake.objects.first { $0.value.name == name }?.key }
        let topHandle = try #require(handle("Top"))
        let subHandle = try #require(handle("Sub"))
        #expect(fake.objects[topHandle]?.parent == 0)
        #expect(fake.objects[subHandle]?.parent == topHandle)
        #expect(fake.objects[try #require(handle("a.txt"))]?.parent == topHandle)
        #expect(fake.objects[try #require(handle("b.txt"))]?.data == Data("bb".utf8))
    }

    @Test func notEnoughSpaceStopsBeforeCreatingAnything() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        fake.freeSpace = 5
        let (model, _) = try await connectedModel(fake)
        let source = try temporaryFolder().appendingPathComponent("big.bin")
        try Data(count: 10).write(to: source)
        model.upload([source])
        try await waitUntil { model.alert != nil }
        #expect(model.alert?.message == MTPError.notEnoughSpace(needed: 10, available: 5).localizedDescription)
        #expect(!fake.commands.contains { $0.op == MTP.Op.sendObjectInfo })
    }

    @Test func filesDraggedOutOfTheAppAreNotCopiedBack() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        let own = LocalFiles.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: own) }
        try Data("x".utf8).write(to: own.appendingPathComponent("a.txt"))
        let before = fake.commands.count
        model.upload([own.appendingPathComponent("a.txt")])
        #expect(model.transfer == nil)
        #expect(fake.commands.count == before)
    }

    @Test func cancelBeforeCopyingStartsSendsNothing() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.05
        let source = try temporaryFolder().appendingPathComponent("s.bin")
        try Data(count: 100).write(to: source)
        model.upload([source])
        try await waitUntil { model.transfer != nil }
        model.cancelTransfer()
        try await waitUntil { model.transfer == nil }
        #expect(model.alert == nil)
        #expect(!fake.commands.contains { $0.op == MTP.Op.sendObjectInfo })
    }

    @Test func unplugMidTransferEndsItAndReturnsToWaiting() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, device) = try await connectedModel(fake)
        fake.readDelay = 0.05
        let source = try temporaryFolder().appendingPathComponent("s.bin")
        try Data(count: 100).write(to: source)
        model.upload([source])
        try await waitUntil { model.transfer != nil }
        device.markDisconnected()
        try await waitUntil { model.device == nil && model.transfer == nil }
        guard case .waiting = model.state else { Issue.record("state should be waiting"); return }
    }

    @Test func shutdownStopsTheTransferAndClosesTheSession() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.05
        let source = try temporaryFolder().appendingPathComponent("s.bin")
        try Data(count: 100).write(to: source)
        model.upload([source])
        try await waitUntil { model.transfer != nil }
        await model.shutdown()
        #expect(model.transfer == nil)
        #expect(fake.commands.last?.op == MTP.Op.closeSession)
    }
}

@MainActor @Suite struct CopyToMacTests {
    @Test func copiesFoldersRecursivelyAndQuarantinesEverything() async throws {
        let fake = FakeDevice()
        let folder = fake.add(.init(parent: 0, name: "DCIM", isFolder: true))
        _ = fake.add(.init(parent: folder, name: "p.jpg", data: Data("jpg".utf8)))
        let (model, _) = try await connectedModel(fake)
        model.selection = [folder]
        let destination = try temporaryFolder()
        model.copySelection(to: destination)
        let file = destination.appendingPathComponent("DCIM/p.jpg")
        try await waitUntil { model.transfer == nil && FileManager.default.fileExists(atPath: file.path) }
        #expect(model.alert == nil)
        #expect(try Data(contentsOf: file) == Data("jpg".utf8))
        for url in [file, destination.appendingPathComponent("DCIM")] {
            #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        }
    }

    /// Two files whose claimed sizes add up past 2⁶⁴ used to trap while totalling the copy.
    @Test func impossibleSizesFailTheCopyInsteadOfCrashing() async throws {
        let fake = FakeDevice()
        let huge = UInt64.max / 2 + 1
        let ids = ["a.bin", "b.bin"].map {
            fake.add(.init(parent: 0, name: $0, data: Data("x".utf8), reportedSize: 0xFFFF_FFFF, exactSize: huge))
        }
        let (model, _) = try await connectedModel(fake)
        model.selection = Set(ids)
        model.copySelection(to: try temporaryFolder())
        try await waitUntil { model.alert != nil }
        #expect(model.transfer == nil)
    }

    @Test func secondTransferWaitsForTheFirst() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "a.txt", data: Data("a".utf8)))
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.05
        model.selection = [handle]
        model.copySelection(to: try temporaryFolder())
        try await waitUntil { model.transfer != nil }
        #expect(!model.canCopy && !model.canModify)
        await #expect(throws: MTPError.transferInProgress) { try await model.exportForDrag(model.rows[0].object) }
    }
}

@MainActor @Suite struct StatusTests {
    @Test func statusCountsSelection() async throws {
        let fake = FakeDevice()
        let ids = ["a", "b", "c"].map { fake.add(.init(parent: 0, name: $0)) }
        let (model, _) = try await connectedModel(fake)
        #expect(model.statusText == "3 items, 20 GB available")
        model.selection = [ids[0], ids[1]]
        #expect(model.statusText == "2 of 3 selected, 20 GB available")
    }

    @Test func progressFallsBackToStepsWithoutBytes() {
        var transfer = Transfer(title: "Deleting")
        #expect(transfer.fraction == nil)
        transfer.totalSteps = 4
        transfer.completedSteps = 1
        #expect(transfer.fraction == 0.25)
        transfer.totalBytes = 100
        transfer.completedBytes = 50
        #expect(transfer.fraction == 0.5)
    }

    @Test func speedWaitsForTwoSecondsOfCopying() {
        var transfer = Transfer(title: "Copying", totalBytes: 1000)
        #expect(transfer.rate(at: 10) == nil)
        transfer.started = 10
        #expect(transfer.rate(at: 20) == nil)
        transfer.completedBytes = 100
        #expect(transfer.rate(at: 11.9) == nil)
        #expect(transfer.rate(at: 12) == 50)
    }

    @Test func timeLeftRoundsUpToWhatItShows() {
        // 10,000 bytes in 100 s: 100 bytes a second.
        var transfer = Transfer(title: "Copying", completedBytes: 10_000, totalBytes: 10_000 + 100 * 3599, started: 0)
        #expect(transfer.remaining(at: 100) == .seconds(3600))
        transfer.totalBytes = 10_000 + 100 * 61
        #expect(transfer.remaining(at: 100) == .seconds(120))
        transfer.totalBytes = 10_000 + 100 * 42
        #expect(transfer.remaining(at: 100) == .seconds(42))
        transfer.totalBytes = 10_000
        #expect(transfer.remaining(at: 100) == nil)
        transfer.totalBytes = 1000
        transfer.cancelRequested = true
        #expect(transfer.remaining(at: 100) == nil)
    }

    /// A device can claim a file is 16 EB and then send one byte a minute; formatting that many
    /// seconds used to crash the app.
    @Test func noEstimateForAnImpossibleTransfer() {
        let transfer = Transfer(title: "Copying", completedBytes: 1, totalBytes: .max, started: 0)
        #expect(transfer.rate(at: 60) != nil)
        #expect(transfer.remaining(at: 60) == nil)
        let justOver = Transfer(title: "Copying", completedBytes: 100,
                                totalBytes: 100 + 100 * UInt64(Transfer.longestEstimate) + 100, started: 0)
        #expect(justOver.remaining(at: 100) == nil)
    }

    @Test func sizesSaturateInsteadOfOverflowing() {
        #expect(UInt64(1).saturatingAdd(2) == 3)
        #expect(UInt64.max.saturatingAdd(1) == .max)
        #expect((UInt64.max / 2 + 1).saturatingAdd(UInt64.max / 2 + 1) == .max)
    }
}

@Suite struct OpenPolicyTests {
    private func row(_ name: String) -> FileRow {
        FileRow(MTPObject(id: 1, storageID: 1, name: name, isFolder: false, size: 1, modified: nil))
    }

    @Test(arguments: ["a.jpg", "a.HEIC", "a.mp4", "a.mp3", "a.pdf", "a.txt", "a.csv", "a.docx", "a.xlsx", "a.json", "a.rtf"])
    func documentsAndMediaOpen(name: String) {
        #expect(row(name).opensDirectly)
    }

    @Test(arguments: ["a.command", "a.sh", "a.tool", "a.py", "a.scpt", "a.jar", "a.app", "a.pkg", "a.dmg", "a.terminal",
                      "a.fileloc", "a.webloc", "a.inetloc", "a.url", "a.svg", "a.html", "a.mobileconfig", "a.shortcut",
                      "a.webarchive", "a.docm", "noextension", "a.jpg.command", "a.unknownext"])
    func anythingThatCouldRunCodeIsOnlyRevealed(name: String) {
        #expect(!row(name).opensDirectly)
    }
}

@MainActor @Suite struct NamePromptTests {
    private func expectRejected(_ model: BrowserModel, _ fake: FakeDevice, _ names: [String], begin: () -> Void) {
        let before = fake.commands.count
        for name in names {
            begin()
            model.nameDraft = name
            model.commitName()
            #expect(model.nameProblem != nil, "\(name)")
            #expect(model.namePrompt != nil, "the sheet stays open for \(name)")
            model.namePrompt = nil
        }
        #expect(fake.commands.count == before)
    }

    @Test func newFolderRejectsBadAndDuplicateNames() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "Caf\u{E9}", isFolder: true))
        let (model, _) = try await connectedModel(fake)
        expectRejected(model, fake, ["..", "a/b", "caf\u{E9}", "cafe\u{301}", "   "]) { model.beginNewFolder() }
    }

    @Test func newFolderSuggestsAFreeNameAndSelectsTheResult() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "Untitled Folder", isFolder: true))
        let (model, _) = try await connectedModel(fake)
        model.beginNewFolder()
        #expect(model.nameDraft == "untitled folder 2")
        #expect(model.nameProblem == nil)
        model.commitName()
        #expect(model.namePrompt == nil)
        try await waitUntil { !model.selectedRows.isEmpty }
        #expect(model.selectedRows.map(\.name) == ["untitled folder 2"])
    }

    @Test func renameChangesTheNameOnTheDevice() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "old.txt"))
        let (model, _) = try await connectedModel(fake)
        model.selection = [handle]
        model.beginRename()
        #expect(model.nameDraft == "old.txt")
        model.nameDraft = "  New.txt "
        model.commitName()
        try await waitUntil { model.rows.map(\.name) == ["New.txt"] }
        #expect(fake.objects[handle]?.name == "New.txt")
        #expect(model.selection == [handle])
    }

    @Test func renameAllowsChangingOnlyTheCase() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "photo.jpg"))
        let (model, _) = try await connectedModel(fake)
        model.selection = [handle]
        model.beginRename()
        model.nameDraft = "Photo.jpg"
        #expect(model.nameProblem == nil)
        model.commitName()
        try await waitUntil { model.rows.map(\.name) == ["Photo.jpg"] }
    }

    @Test func renameRejectsClashesAndBadNames() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "a.txt"))
        _ = fake.add(.init(parent: 0, name: "b.txt"))
        let (model, _) = try await connectedModel(fake)
        expectRejected(model, fake, ["B.TXT", "x/y", "", ".."]) {
            model.selection = [handle]
            model.beginRename()
        }
    }

    @Test func unchangedRenameDoesNothing() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        let before = fake.commands.count
        model.selection = [handle]
        model.beginRename()
        model.commitName()
        #expect(model.namePrompt == nil && model.transfer == nil)
        #expect(fake.commands.count == before)
    }

    @Test func readOnlyStorageRefusesNamePrompts() async throws {
        let fake = FakeDevice()
        fake.storageAccess = 1
        let handle = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        model.selection = [handle]
        model.beginRename()
        model.beginNewFolder()
        #expect(model.namePrompt == nil)
    }

    @Test func failuresGetATitleNamingTheAction() async throws {
        let fake = FakeDevice()
        let handle = fake.add(.init(parent: 0, name: "a.txt"))
        let (model, _) = try await connectedModel(fake)
        fake.override = { c in c.op == MTP.Op.setObjectPropValue ? [FakeDevice.response(0x200F, c.tid)] : nil }
        model.selection = [handle]
        model.beginRename()
        model.nameDraft = "b.txt"
        model.commitName()
        try await waitUntil { model.alert != nil }
        #expect(model.alert?.title == "Renaming “a.txt” failed")
        #expect(model.alert?.message.contains("access denied") == true)
    }

    @Test func uploadRenamesAroundExistingNames() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "Caf\u{E9}.txt"))
        let (model, _) = try await connectedModel(fake)
        let source = try temporaryFolder().appendingPathComponent("cafe\u{301}.txt")
        try Data("hi".utf8).write(to: source)
        model.upload([source])
        try await waitUntil { model.rows.count == 2 }
        #expect(model.alert == nil)
        #expect(Set(fake.objects.values.map(\.name)) == ["Caf\u{E9}.txt", "cafe\u{301} 2.txt"])
    }
}

@MainActor @Suite struct QuickLookTests {
    private func downloads(_ fake: FakeDevice) -> Int { fake.commands.filter { $0.op == MTP.Op.getObject }.count }

    @Test func previewCopiesTheFileOnceAndClosesOnToggle() async throws {
        let fake = FakeDevice()
        let id = fake.add(.init(parent: 0, name: "p.jpg", data: Data("jpg".utf8)))
        let (model, _) = try await connectedModel(fake)
        model.selection = [id]
        model.togglePreview()
        try await waitUntil { model.previewURL != nil }
        let url = try #require(model.previewURL)
        #expect(try Data(contentsOf: url) == Data("jpg".utf8))
        #expect(url.lastPathComponent == "p.jpg")

        model.togglePreview()
        #expect(model.previewURL == nil)
        model.togglePreview()
        try await waitUntil { model.previewURL != nil }
        #expect(model.previewURL == url)
        #expect(downloads(fake) == 1)
    }

    @Test func previewFollowsTheSelection() async throws {
        let fake = FakeDevice()
        let a = fake.add(.init(parent: 0, name: "a.txt", data: Data("a".utf8)))
        let b = fake.add(.init(parent: 0, name: "b.txt", data: Data("b".utf8)))
        let (model, _) = try await connectedModel(fake)
        model.selection = [a]
        model.previewSelection()
        try await waitUntil { model.previewURL?.lastPathComponent == "a.txt" }
        model.selection = [b]
        model.previewSelection()
        try await waitUntil { model.previewURL?.lastPathComponent == "b.txt" }
        #expect(try Data(contentsOf: #require(model.previewURL)) == Data("b".utf8))
    }

    @Test func foldersAreNotPreviewed() async throws {
        let fake = FakeDevice()
        let folder = fake.add(.init(parent: 0, name: "DCIM", isFolder: true))
        let (model, _) = try await connectedModel(fake)
        model.selection = [folder]
        #expect(!model.canPreview)
        model.togglePreview()
        #expect(model.transfer == nil && model.previewURL == nil)
    }

    @Test func aNewSelectionSupersedesACopyInProgress() async throws {
        let fake = FakeDevice()
        let a = fake.add(.init(parent: 0, name: "a.mov", data: Data(count: 200_000)))
        let b = fake.add(.init(parent: 0, name: "b.txt", data: Data("b".utf8)))
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.05
        model.selection = [a]
        model.togglePreview()
        try await waitUntil { model.transfer != nil }
        // Still copying, so nothing to show yet, but the panel is on its way and follows the selection.
        #expect(model.isPreviewing && model.previewURL == nil)
        fake.readDelay = 0
        model.selection = [b]
        model.previewSelection()
        try await waitUntil { model.previewURL?.lastPathComponent == "b.txt" }
        #expect(try Data(contentsOf: #require(model.previewURL)) == Data("b".utf8))
        #expect(model.alert == nil)
        try await waitUntil { model.transfer == nil && model.previewURL?.lastPathComponent == "b.txt" }
    }

    @Test func unplugDuringACopyClosesThePreviewQuietly() async throws {
        let fake = FakeDevice()
        let id = fake.add(.init(parent: 0, name: "big.mov", data: Data(count: 200_000)))
        let (model, device) = try await connectedModel(fake)
        fake.readDelay = 0.05
        model.selection = [id]
        model.togglePreview()
        try await waitUntil { model.transfer != nil }
        device.markDisconnected()
        try await waitUntil { model.device == nil && model.transfer == nil }
        #expect(!model.isPreviewing && model.previewURL == nil)
        #expect(model.alert == nil)
    }

    @Test func releasingTheDeviceDeletesItsPreviewCopies() async throws {
        let fake = FakeDevice()
        let id = fake.add(.init(parent: 0, name: "p.jpg", data: Data("jpg".utf8)))
        let (model, device) = try await connectedModel(fake)
        model.selection = [id]
        model.togglePreview()
        try await waitUntil { model.previewURL != nil }
        let folder = try #require(model.previewURL).deletingLastPathComponent()
        device.markDisconnected()
        try await waitUntil { !FileManager.default.fileExists(atPath: folder.path) }
    }

    @Test func closingWhileCopyingCancelsTheCopy() async throws {
        let fake = FakeDevice()
        let id = fake.add(.init(parent: 0, name: "big.mov", data: Data(count: 200_000)))
        let (model, _) = try await connectedModel(fake)
        fake.readDelay = 0.05
        model.selection = [id]
        model.togglePreview()
        try await waitUntil { model.transfer != nil }
        model.togglePreview()
        try await waitUntil { model.transfer == nil }
        #expect(model.previewURL == nil)
        #expect(model.alert == nil)
    }
}

/// A value tests change while the model reads it from another thread.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@MainActor @Suite struct HeldDeviceTests {
    @Test func aHeldPhoneIsNamedThenConnectsOnceFree() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let holder = Locked<String?>("ptpcamerad")
        let opens = Locked(0)
        let source = BrowserModel.DeviceSource(
            candidates: { [MTPCandidate(id: 1, productName: "Pixel 6 Pro", holder: holder.value)] },
            unsharedAndroids: { [] },
            open: { _, _ in
                opens.value += 1
                return try MTPDevice.testDevice(fake)
            })
        let model = BrowserModel(autoConnect: false, source: source)

        await model.tick()
        guard case .held(let device, let by) = model.state else { Issue.record("should be held, is \(model.state)"); return }
        #expect(device == "Pixel 6 Pro" && by == "ptpcamerad")
        // Opening would only fail with "busy", so it isn't tried while the phone is held.
        #expect(opens.value == 0)

        holder.value = nil
        await model.tick()
        guard case .connected = model.state else { Issue.record("should be connected, is \(model.state)"); return }
        #expect(opens.value == 1)
    }

    @Test func aFreePhoneIsPreferredOverAHeldOne() async throws {
        let fake = FakeDevice()
        _ = fake.add(.init(parent: 0, name: "a.txt"))
        let opened = Locked<UInt64?>(nil)
        let source = BrowserModel.DeviceSource(
            candidates: { [MTPCandidate(id: 1, productName: "Held", holder: "Image Capture"),
                           MTPCandidate(id: 2, productName: "Free", holder: nil)] },
            unsharedAndroids: { [] },
            open: { candidate, _ in
                opened.value = candidate.id
                return try MTPDevice.testDevice(fake)
            })
        let model = BrowserModel(autoConnect: false, source: source)
        await model.tick()
        guard case .connected = model.state else { Issue.record("should be connected, is \(model.state)"); return }
        #expect(opened.value == 2)
    }

    @Test func noPhoneIsWaitingAndNamesOneInAnotherMode() async throws {
        let source = BrowserModel.DeviceSource(
            candidates: { [] },
            unsharedAndroids: { [UnsharedAndroid(productName: "Pixel 6 Pro", mode: .webcam)] },
            open: { _, _ in throw MTPError.disconnected })
        let model = BrowserModel(autoConnect: false, source: source)
        await model.tick()
        guard case .waiting = model.state else { Issue.record("should be waiting, is \(model.state)"); return }
        #expect(model.unshared == UnsharedAndroid(productName: "Pixel 6 Pro", mode: .webcam))
    }
}
