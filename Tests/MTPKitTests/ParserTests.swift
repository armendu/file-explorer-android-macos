import Foundation
import Testing
@testable import MTPKit

@Suite struct ContainerParserTests {
    private func feed(_ parser: inout ContainerParser, _ data: Data, into payload: inout Data) throws -> MTPSession.Response? {
        try data.withUnsafeBytes { buffer in
            try parser.feed(buffer) { payload.append(contentsOf: $0) }
        }
    }

    private func data(_ payload: Data, tid: UInt32, length: UInt32? = nil) -> Data {
        MTP.container(MTP.Container.data, 0x1009, tid, length: length ?? UInt32(12 + payload.count)) + payload
    }

    @Test func dataThenResponse() throws {
        var parser = ContainerParser(transactionID: 7)
        var payload = Data()
        #expect(try feed(&parser, data(Data("hello".utf8), tid: 7), into: &payload) == nil)
        let response = try feed(&parser, FakeDevice.response(0x2001, 7, [1, 2]), into: &payload)
        #expect(response?.code == 0x2001)
        #expect(response?.params == [1, 2])
        #expect(payload == Data("hello".utf8))
    }

    @Test func responseInSameTransferWhenDeviceSkipsZLP() throws {
        var parser = ContainerParser(transactionID: 3)
        var payload = Data()
        let body = Data(repeating: 0xAB, count: 500)
        let response = try feed(&parser, data(body, tid: 3) + FakeDevice.response(0x2001, 3), into: &payload)
        #expect(response?.code == 0x2001)
        #expect(payload == body)
    }

    @Test func staleContainersAndEventsAreIgnored() throws {
        var parser = ContainerParser(transactionID: 9)
        var payload = Data()
        let event = MTP.container(4, 0x4002, 9, [5])
        #expect(try feed(&parser, FakeDevice.response(0x2001, 8), into: &payload) == nil)
        #expect(try feed(&parser, data(Data("old".utf8), tid: 8), into: &payload) == nil)
        #expect(try feed(&parser, event, into: &payload) == nil)
        #expect(try feed(&parser, data(Data("new".utf8), tid: 9), into: &payload) == nil)
        #expect(try feed(&parser, FakeDevice.response(0x2001, 9), into: &payload)?.code == 0x2001)
        #expect(payload == Data("new".utf8))
    }

    @Test func unknownLengthEndsAtShortTransferOrZLP() throws {
        var parser = ContainerParser(transactionID: 1)
        var payload = Data()
        _ = try feed(&parser, data(Data("abc".utf8), tid: 1, length: 0xFFFF_FFFF), into: &payload)
        #expect(try feed(&parser, FakeDevice.response(0x2001, 1), into: &payload)?.code == 0x2001)
        #expect(payload == Data("abc".utf8))

        var exact = ContainerParser(transactionID: 2)
        var big = Data()
        let full = data(Data(repeating: 1, count: mtpChunkSize - 12), tid: 2, length: 0xFFFF_FFFF)
        _ = try feed(&exact, full, into: &big)
        _ = try feed(&exact, Data(), into: &big)
        #expect(try feed(&exact, FakeDevice.response(0x2001, 2), into: &big)?.code == 0x2001)
        #expect(big.count == mtpChunkSize - 12)
    }

    @Test func shortHeaderIsRejected() {
        var parser = ContainerParser(transactionID: 1)
        var payload = Data()
        #expect(throws: MTPError.self) { try feed(&parser, Data([1, 2, 3, 4, 5]), into: &payload) }
    }

    @Test func undersizedLengthsDontUnderflow() throws {
        var parser = ContainerParser(transactionID: 1)
        var payload = Data()
        _ = try feed(&parser, data(Data(), tid: 1, length: 4), into: &payload)
        let tinyResponse = MTP.container(MTP.Container.response, 0x2001, 1, length: 3)
        #expect(try feed(&parser, tinyResponse, into: &payload)?.code == 0x2001)
        #expect(payload.isEmpty)
    }

    @Test func emptyTransfersBetweenContainersAreIgnored() throws {
        var parser = ContainerParser(transactionID: 1)
        var payload = Data()
        #expect(try feed(&parser, Data(), into: &payload) == nil)
        #expect(try feed(&parser, FakeDevice.response(0x2001, 1), into: &payload)?.code == 0x2001)
    }
}

@Suite struct ParserSpanningTests {
    @Test func staleDataSpanningSeveralTransfersIsSkipped() throws {
        let stale = FakeDevice.dataTransfers(Data(repeating: 9, count: 2 * mtpChunkSize + 100),
                                             FakeDevice.Command(op: 0x1009, tid: 4, params: [], data: nil))
        var parser = ContainerParser(transactionID: 5)
        var payload = Data()
        for transfer in stale + [MTP.container(MTP.Container.data, 0x1009, 5, length: 15) + Data("new".utf8)] {
            #expect(try transfer.withUnsafeBytes { try parser.feed($0) { payload.append(contentsOf: $0) } } == nil)
        }
        let response = try FakeDevice.response(0x2001, 5).withUnsafeBytes { try parser.feed($0) { _ in } }
        #expect(response?.code == 0x2001)
        #expect(payload == Data("new".utf8))
    }
}

@Suite struct ParserBoundaryTests {
    @Test func eventSpanningTransfersIsSkippedWhole() throws {
        var parser = ContainerParser(transactionID: 2)
        let event = MTP.container(4, 0x4002, 2, length: 12 + 40) + Data(count: 10)
        #expect(try event.withUnsafeBytes { try parser.feed($0) { _ in } } == nil)
        #expect(try Data(repeating: 0xFF, count: 30).withUnsafeBytes { try parser.feed($0) { _ in } } == nil)
        let response = try FakeDevice.response(0x2001, 2).withUnsafeBytes { try parser.feed($0) { _ in } }
        #expect(response?.code == 0x2001)
    }

    @Test func responseLongerThanItsTransferIsRejected() {
        var parser = ContainerParser(transactionID: 1)
        let response = MTP.container(MTP.Container.response, 0x2001, 1, [1], length: 0x10_0000)
        #expect(throws: MTPError.self) { try response.withUnsafeBytes { try parser.feed($0) { _ in } } }
    }
}
