import Foundation
import Testing
@testable import MTPKit

@Suite struct BytesTests {
    @Test func stringRoundTrip() throws {
        for text in ["", "a", "Ünïcødé 📷 файл", String(repeating: "x", count: 254)] {
            var w = ByteWriter()
            try w.string(text)
            var r = ByteReader(w.data)
            #expect(try r.string() == text)
            #expect(r.remaining == 0)
        }
    }

    @Test func writerRejectsNamesTooLongForMTP() {
        var w = ByteWriter()
        #expect(throws: MTPError.self) { try w.string(String(repeating: "x", count: 255)) }
    }

    @Test func truncatedDataThrows() {
        var r = ByteReader(Data([1, 2, 3]))
        #expect(throws: MTPError.self) { try r.u32() }
        var s = ByteReader(Data([10, 0x41, 0]))
        #expect(throws: MTPError.self) { try s.string() }
    }

    @Test func hostileArrayCountsThrowInsteadOfAllocating() {
        var w = ByteWriter()
        w.u32(0xFFFF_FFFF)
        w.u32(1)
        var r32 = ByteReader(w.data)
        #expect(throws: MTPError.self) { try r32.u32Array() }
        var r16 = ByteReader(w.data)
        #expect(throws: MTPError.self) { try r16.u16Array() }
    }

    @Test func integersAreLittleEndian() throws {
        var w = ByteWriter()
        w.u16(0x0102); w.u32(0x0304_0506); FakeDevice.u64(0x0708_090A_0B0C_0D0E, into: &w)
        #expect(Array(w.data.prefix(2)) == [0x02, 0x01])
        var r = ByteReader(w.data)
        #expect(try r.u16() == 0x0102)
        #expect(try r.u32() == 0x0304_0506)
        #expect(try r.u64() == 0x0708_090A_0B0C_0D0E)
    }
}

@Suite struct FileNameTests {
    @Test(arguments: [
        ("..", "Untitled"), (".", "Untitled"), ("", "Untitled"),
        ("a/b", "a_b"), ("../../etc", ".._.._etc"), ("a:b", "a_b"),
        ("nul\u{0}byte", "nulbyte"), ("line\nbreak", "linebreak"),
        ("photo\u{202E}gpj.command", "photogpj.command"), ("\u{2066}x\u{2069}", "x"),
        ("normal.jpg", "normal.jpg"), (".hidden", ".hidden"), ("👨‍👩‍👧 family.png", "👨‍👩‍👧 family.png"),
    ])
    func sanitizes(raw: String, expected: String) {
        #expect(FileName.sanitized(raw) == expected)
    }

    @Test func longNamesFitTheMacLimitAndKeepTheExtension() {
        let name = FileName.sanitized(String(repeating: "ж", count: 300) + ".jpg")
        #expect(name.utf8.count <= 255)
        #expect(name.hasSuffix(".jpg"))
        let noExt = FileName.sanitized(String(repeating: "a", count: 400))
        #expect(noExt.utf8.count == 255)
    }

    @Test func uniqueNamesFollowFinderStyle() {
        let taken: Set<String> = ["a.txt", "a 2.txt", "folder", ".hidden", "noext"]
        #expect(FileName.unique("a.txt") { taken.contains($0) } == "a 3.txt")
        #expect(FileName.unique("folder", isFolder: true) { taken.contains($0) } == "folder 2")
        #expect(FileName.unique("my.folder", isFolder: true) { $0 == "my.folder" } == "my.folder 2")
        #expect(FileName.unique(".hidden") { taken.contains($0) } == ".hidden 2")
        #expect(FileName.unique("free.txt") { taken.contains($0) } == "free.txt")
    }

    @Test func deviceNameValidation() {
        #expect(FileName.deviceNameProblem("Photos") == nil)
        #expect(FileName.deviceNameProblem("  ") != nil)
        #expect(FileName.deviceNameProblem("..") != nil)
        #expect(FileName.deviceNameProblem("a/b") != nil)
        #expect(FileName.deviceNameProblem("tab\there") != nil)
        #expect(FileName.deviceNameProblem(String(repeating: "x", count: 255)) != nil)
    }

    @Test func dates() {
        let utc = MTP.parseDate("20240305T203631Z")
        #expect(utc == Date(timeIntervalSince1970: 1_709_670_991))
        #expect(MTP.parseDate("20240305T213631+0100") == utc)
        #expect(MTP.parseDate("20240305T203631.5Z") == utc)
        #expect(MTP.parseDate("20240305T203631") != nil)
        for bad in ["", "garbage", "20241305T203631", "20240305X203631", "2024030", "20240305T256631"] {
            #expect(MTP.parseDate(bad) == nil)
        }
    }
}

@Suite struct NameLimitTests {
    @Test(arguments: [
        String(repeating: "a", count: 255),
        String(repeating: "a", count: 254),
        String(repeating: "a", count: 251) + ".jpg",
        String(repeating: "界", count: 85),
        String(repeating: "界", count: 83) + ".png",
    ])
    func uniqueTerminatesAtTheByteLimit(name: String) {
        let result = FileName.unique(name) { $0 == name }
        #expect(result != name)
        #expect(result.utf8.count <= FileName.maxLocalBytes)
        let device = FileName.unique(name, limit: FileName.maxDeviceBytes) { $0 == name }
        #expect(FileName.deviceNameProblem(device) == nil)
    }

    @Test func truncationNeverProducesHiddenOrEmptyNames() {
        let marks = String(repeating: "\u{0301}", count: 300)
        let withExtension = FileName.sanitized("a" + marks + ".command")
        #expect(!withExtension.hasPrefix("."))
        #expect(withExtension.utf8.count <= 255)
        let bare = FileName.sanitized("a" + marks)
        #expect(!bare.isEmpty && bare.utf8.count <= 255)
        #expect(FileName.sanitized(String(repeating: "\u{0301}", count: 300)).utf8.count <= 255)
    }

    @Test func invisibleCharactersAreRemoved() {
        #expect(FileName.sanitized("\u{200B}a\u{FEFF}b\u{2028}c\u{2029}") == "abc")
        #expect(FileName.deviceNameProblem("a\u{200B}b") != nil)
        #expect(FileName.deviceNameProblem("a:b") != nil)
    }
}

@Suite struct NameMatchingTests {
    @Test func composedAndDecomposedNamesMatch() {
        #expect(FileName.matchKey("Caf\u{E9}.JPG") == FileName.matchKey("cafe\u{301}.jpg"))
        #expect(FileName.matchKey("a.txt") != FileName.matchKey("b.txt"))
    }

    @Test func fillerCharactersAreRemovedButEmojiSurvive() {
        #expect(FileName.sanitized("a\u{3164}b\u{115F}c\u{FFA0}d\u{034F}") == "abcd")
        #expect(FileName.sanitized("\u{2764}\u{FE0F} love.jpg") == "\u{2764}\u{FE0F} love.jpg")
        #expect(FileName.sanitized("\u{3164}") == "Untitled")
    }

    @Test(arguments: ["+0240305T203631", "2024+305T203631", "20240305T2036 1", "２０２４0305T203631"])
    func datesRejectNonDigits(text: String) {
        #expect(MTP.parseDate(text) == nil)
    }

    @Test func malformedZoneFallsBackToLocalTime() {
        let local = MTP.parseDate("20240305T203631")
        #expect(MTP.parseDate("20240305T203631+0x00") == local)
        #expect(MTP.parseDate("20240305T203631-0100") == Date(timeIntervalSince1970: 1_709_674_591))
    }
}
