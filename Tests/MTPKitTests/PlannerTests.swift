import Foundation
import Testing
@testable import MTPKit

@Suite struct DownloadPlanTests {
    private func object(_ id: UInt32, _ name: String, folder: Bool = false, size: UInt64 = 1) -> MTPObject {
        MTPObject(id: id, storageID: 1, name: name, isFolder: folder, size: folder ? 0 : size, modified: nil)
    }

    @Test func hostileNamesStayInsideTheChosenFolder() async throws {
        let base = try temporaryFolder()
        let root = object(1, "..", folder: true)
        let tree: [UInt32: [MTPObject]] = [
            1: [object(2, "..", folder: true), object(3, "../escape.sh")],
            2: [object(4, "/etc/passwd")],
        ]
        let plan = try await TransferPlanner.download([root], into: base) { tree[$0.id] ?? [] }
        let all = plan.folders + plan.files.map(\.destination)
        #expect(all.count == 4)
        for url in all { #expect(url.standardizedFileURL.path.hasPrefix(base.standardizedFileURL.path + "/")) }
    }

    @Test func folderCyclesTerminate() async throws {
        let base = try temporaryFolder()
        let a = object(1, "a", folder: true)
        let b = object(2, "b", folder: true)
        let tree: [UInt32: [MTPObject]] = [1: [b], 2: [a, object(3, "f.txt")]]
        let plan = try await TransferPlanner.download([a], into: base) { tree[$0.id] ?? [] }
        #expect(plan.folders.count == 2)
        #expect(plan.files.count == 1)
    }

    @Test func caseInsensitiveDuplicatesGetDistinctNames() async throws {
        let base = try temporaryFolder()
        try Data().write(to: base.appendingPathComponent("existing.txt"))
        let roots = [object(1, "Photo.jpg"), object(2, "photo.jpg"), object(3, "existing.txt"), object(4, "a:b"), object(5, "a_b")]
        let plan = try await TransferPlanner.download(roots, into: base) { _ in [] }
        let names = plan.files.map(\.destination.lastPathComponent)
        #expect(names == ["Photo.jpg", "photo 2.jpg", "existing 2.txt", "a_b", "a_b 2"])
        #expect(Set(names.map { $0.lowercased() }).count == names.count)
    }

    @Test func totalsOnlyCountFiles() async throws {
        let base = try temporaryFolder()
        let plan = try await TransferPlanner.download([object(1, "d", folder: true)], into: base) { _ in
            [self.object(2, "x", size: 10), self.object(3, "y", size: 5)]
        }
        #expect(plan.files.map(\.object.size) == [10, 5])
        #expect(plan.roots.map(\.lastPathComponent) == ["d"])
    }

    @Test func listingErrorsPropagate() async throws {
        let base = try temporaryFolder()
        await #expect(throws: MTPError.cancelled) {
            try await TransferPlanner.download([object(1, "d", folder: true)], into: base) { _ in throw MTPError.cancelled }
        }
    }
}

@Suite struct UploadPlanTests {
    @Test func walksFoldersParentsFirstAndSkipsLinksAndDSStore() throws {
        let base = try temporaryFolder()
        let top = base.appendingPathComponent("Top")
        try FileManager.default.createDirectory(at: top.appendingPathComponent("Sub"), withIntermediateDirectories: true)
        try Data(count: 3).write(to: top.appendingPathComponent("a.txt"))
        try Data(count: 5).write(to: top.appendingPathComponent("Sub/b.txt"))
        try Data().write(to: top.appendingPathComponent(".DS_Store"))
        try FileManager.default.createSymbolicLink(at: top.appendingPathComponent("loop"), withDestinationURL: top)
        try FileManager.default.createSymbolicLink(at: top.appendingPathComponent("secret"),
                                                   withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))

        let plan = try TransferPlanner.upload([top])
        #expect(plan.map(\.path) == [["Top"], ["Top", "Sub"], ["Top", "Sub", "b.txt"], ["Top", "a.txt"]])
        #expect(plan.map(\.isFolder) == [true, true, false, false])
        #expect(plan.reduce(0) { $0 + $1.size } == 8)
    }

    @Test func topLevelSymlinkIsFollowed() throws {
        let base = try temporaryFolder()
        let real = base.appendingPathComponent("real.txt")
        try Data(count: 4).write(to: real)
        let link = base.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let plan = try TransferPlanner.upload([link])
        #expect(plan.map(\.path) == [["real.txt"]])
        #expect(plan.first?.size == 4)
    }

    @Test func missingSourceThrows() {
        #expect(throws: (any Error).self) { try TransferPlanner.upload([URL(fileURLWithPath: "/nonexistent/\(UUID())")]) }
    }
}

@Suite struct DestinationEdgeTests {
    @Test func rootDestinationIsAllowed() async throws {
        let name = "zz-\(UUID().uuidString)"
        let object = MTPObject(id: 1, storageID: 1, name: name, isFolder: false, size: 1, modified: nil)
        let plan = try await TransferPlanner.download([object], into: URL(fileURLWithPath: "/")) { _ in [] }
        #expect(plan.files.first?.destination.path == "/" + name)
    }
}

@Suite struct CollisionTests {
    private func file(_ id: UInt32, _ name: String) -> MTPObject {
        MTPObject(id: id, storageID: 1, name: name, isFolder: false, size: 1, modified: nil)
    }

    @Test func composedAndDecomposedNamesGetDistinctFiles() async throws {
        let base = try temporaryFolder()
        let plan = try await TransferPlanner.download([file(1, "Caf\u{E9}.txt"), file(2, "Cafe\u{301}.txt")], into: base) { _ in [] }
        #expect(plan.files.map(\.destination.lastPathComponent) == ["Caf\u{E9}.txt", "Cafe\u{301} 2.txt"])
    }

    @Test func danglingSymlinkNameIsNotReused() async throws {
        let base = try temporaryFolder()
        try FileManager.default.createSymbolicLink(at: base.appendingPathComponent("a.txt"),
                                                   withDestinationURL: URL(fileURLWithPath: "/nonexistent/\(UUID())"))
        let plan = try await TransferPlanner.download([file(1, "a.txt")], into: base) { _ in [] }
        #expect(plan.files.map(\.destination.lastPathComponent) == ["a 2.txt"])
    }
}

@Suite struct DeviceNameTests {
    private func item(_ path: [String], folder: Bool = false) -> PlannedUpload {
        PlannedUpload(source: URL(fileURLWithPath: "/dev/null"), path: path, isFolder: folder, size: 0)
    }

    @Test func clashesAreRenamedPerFolder() throws {
        let plan = [item(["Docs"], folder: true), item(["Docs", "a.txt"]), item(["Docs", "A.TXT"]),
                    item(["photo.jpg"]), item(["PHOTO.jpg"])]
        let names = try TransferPlanner.deviceNames(for: plan, existing: ["docs", "Photo.JPG"])
        #expect(names == ["Docs 2", "a.txt", "A 2.TXT", "photo 2.jpg", "PHOTO 3.jpg"])
    }

    @Test func macOnlyCharactersAreCleanedInsteadOfFailing() throws {
        let names = try TransferPlanner.deviceNames(for: [item(["a:b.txt"]), item(["x\u{200B}y"])], existing: [])
        #expect(names == ["a_b.txt", "xy"])
    }

    @Test func longNamesAreShortenedToFitTheDevice() throws {
        let long = String(repeating: "界", count: 120) + ".png"
        let names = try TransferPlanner.deviceNames(for: [item([long]), item([long])], existing: [])
        for name in names {
            #expect(FileName.deviceNameProblem(name) == nil)
            #expect(name.hasSuffix(".png"))
        }
        #expect(Set(names).count == 2)
    }
}
