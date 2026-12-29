import Foundation
import Testing
@testable import FitAnalyzer

/// (field number, size in bytes, base type) as stored in a definition message.
private typealias Field = (number: UInt8, size: UInt8, type: UInt8)

private let timestamp: Field = (253, 4, 0x86)
private let heartRate: Field = (3, 1, 0x02)

private func definition(
    local: UInt8 = 0, global: UInt16 = 20, bigEndian: Bool = false, _ fields: [Field], developerSizes: [UInt8] = []
) -> [UInt8] {
    let low = UInt8(global & 0xFF), high = UInt8(global >> 8)
    var bytes: [UInt8] = [(developerSizes.isEmpty ? 0x40 : 0x60) | local, 0, bigEndian ? 1 : 0]
    bytes += bigEndian ? [high, low] : [low, high]
    bytes.append(UInt8(fields.count))
    for field in fields { bytes += [field.number, field.size, field.type] }
    if !developerSizes.isEmpty {
        bytes.append(UInt8(developerSizes.count))
        for (i, size) in developerSizes.enumerated() { bytes += [UInt8(i), size, 0] }
    }
    return bytes
}

private func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

/// Wraps records in a FIT header and trailing CRC (zero: the decoder does not check it).
private func file(_ records: [UInt8]..., headerSize: UInt8 = 14) -> Data {
    let body = records.flatMap { $0 }
    var bytes: [UInt8] = [headerSize, 0x20, 0, 0]
    bytes += little(UInt32(body.count))
    bytes += Array(".FIT".utf8)
    bytes += [UInt8](repeating: 0, count: Int(headerSize) - 12)
    bytes += body
    bytes += [0, 0]
    return Data(bytes)
}

private extension FitMessage {
    func int(_ field: UInt8) -> Int64? {
        if case .int(let value)? = fields[field] { return value }
        return nil
    }
    func string(_ field: UInt8) -> String? {
        if case .string(let value)? = fields[field] { return value }
        return nil
    }
}

struct FitFileTests {
    @Test(arguments: ["", "short", "This is plain text, not a FIT file."])
    func rejectsOtherFiles(contents: String) {
        #expect(throws: FitError.notAFitFile) { try FitDecoder.decode(Data(contents.utf8)) }
    }

    @Test(arguments: [UInt8(12), 14])
    func readsBothHeaderSizes(headerSize: UInt8) throws {
        let messages = try FitDecoder.decode(file(definition([heartRate]), [0, 150], headerSize: headerSize))
        #expect(messages.map(\.globalNumber) == [20])
        #expect(messages.first?.int(3) == 150)
    }

    @Test func readsChainedFiles() throws {
        let messages = try FitDecoder.decode(
            file(definition([heartRate]), [0, 150]) + file(definition([heartRate]), [0, 160]))
        #expect(messages.map { $0.int(3) } == [150, 160])
        #expect(messages.map(\.recording) == [0, 1])
    }

    @Test func truncatedFileKeepsCompleteMessages() throws {
        let data = file(definition([timestamp]), [0] + little(UInt32(1000)), [0] + little(UInt32(1001)))
        // Drop the CRC and the last two bytes of the second record.
        #expect(try FitDecoder.decode(data.dropLast(4)).map { $0.int(253) } == [1000])
    }

    @Test func stopsAtDataWithoutADefinition() throws {
        let messages = try FitDecoder.decode(file(definition([heartRate]), [0, 150], [1, 160], [0, 170]))
        #expect(messages.map { $0.int(3) } == [150])
    }
}

struct FitRecordTests {
    @Test func readsBothByteOrders() throws {
        let distance: Field = (5, 4, 0x86)
        let messages = try FitDecoder.decode(file(
            definition(local: 0, global: 0x0114, [distance]), [0, 0x04, 0x03, 0x02, 0x01],
            definition(local: 1, global: 0x0114, bigEndian: true, [distance]), [1, 0x01, 0x02, 0x03, 0x04]))
        #expect(messages.map(\.globalNumber) == [0x0114, 0x0114])
        #expect(messages.map { $0.int(5) } == [0x0102_0304, 0x0102_0304])
    }

    @Test func localTypesCanBeInterleavedAndRedefined() throws {
        let messages = try FitDecoder.decode(file(
            definition(local: 0, global: 20, [heartRate]), definition(local: 1, global: 19, [(15, 1, 0x02)]),
            [0, 150], [1, 140], [0, 151],
            definition(local: 0, global: 18, [(16, 1, 0x02)]), [0, 145]))
        #expect(messages.map(\.globalNumber) == [20, 19, 20, 18])
        #expect(messages.last?.int(16) == 145)
        #expect(messages.last?.int(3) == nil)
    }

    @Test func developerFieldsAreSkipped() throws {
        let messages = try FitDecoder.decode(file(
            definition([heartRate], developerSizes: [2, 1]), [0, 150, 9, 9, 9], [0, 151, 9, 9, 9]))
        #expect(messages.map { $0.int(3) } == [150, 151])
        #expect(messages.map(\.fields.count) == [1, 1])
    }

    @Test func compressedTimestampsFollowTheLastFullOne() throws {
        // 1000 ends in 8 (mod 32). Offset 10 is 2 s later; offset 3 has wrapped round.
        let messages = try FitDecoder.decode(file(
            definition(local: 0, [timestamp]), definition(local: 1, [heartRate]),
            [0] + little(UInt32(1000)), [0xA0 | 10, 150], [0xA0 | 3, 151]))
        #expect(messages.map { $0.int(253) } == [1000, 1002, 1027])
        #expect(messages.map { $0.int(3) } == [nil, 150, 151])
    }
}

struct FitValueTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let type: UInt8
        let valid: [UInt8]
        let expected: Double
        let invalid: [UInt8]
        var testDescription: String { name }
    }

    static let cases = [
        Case(name: "enum", type: 0x00, valid: [4], expected: 4, invalid: [0xFF]),
        Case(name: "sint8", type: 0x01, valid: [0xFE], expected: -2, invalid: [0x7F]),
        Case(name: "uint8", type: 0x02, valid: [200], expected: 200, invalid: [0xFF]),
        Case(name: "sint16", type: 0x83, valid: little(Int16(-300)), expected: -300, invalid: little(Int16.max)),
        Case(name: "uint16", type: 0x84, valid: little(UInt16(40_000)), expected: 40_000, invalid: little(UInt16.max)),
        Case(name: "sint32", type: 0x85, valid: little(Int32(-70_000)), expected: -70_000, invalid: little(Int32.max)),
        Case(name: "uint32", type: 0x86, valid: little(UInt32(3_000_000_000)), expected: 3_000_000_000, invalid: little(UInt32.max)),
        Case(name: "float32", type: 0x88, valid: little(Float(1.5).bitPattern), expected: 1.5, invalid: little(UInt32.max)),
        Case(name: "float64", type: 0x89, valid: little((-2.25).bitPattern), expected: -2.25, invalid: little(UInt64.max)),
        Case(name: "uint8z", type: 0x0A, valid: [255], expected: 255, invalid: [0]),
        Case(name: "uint16z", type: 0x8B, valid: little(UInt16.max), expected: 65_535, invalid: [0, 0]),
        Case(name: "uint32z", type: 0x8C, valid: little(UInt32(7)), expected: 7, invalid: [0, 0, 0, 0]),
        Case(name: "byte", type: 0x0D, valid: [1], expected: 1, invalid: [0xFF]),
        Case(name: "sint64", type: 0x8E, valid: little(Int64(-5)), expected: -5, invalid: little(Int64.max)),
        Case(name: "uint64", type: 0x8F, valid: little(UInt64(5)), expected: 5, invalid: little(UInt64.max)),
        Case(name: "uint64z", type: 0x90, valid: little(UInt64(5)), expected: 5, invalid: little(UInt64(0))),
    ]

    @Test(arguments: cases)
    func readsNumbersAndDropsInvalidOnes(_ c: Case) throws {
        let messages = try FitDecoder.decode(file(
            definition([(1, UInt8(c.valid.count), c.type)]), [0] + c.valid, [0] + c.invalid))
        #expect(messages.map { $0.number(1) } == [c.expected, nil])
    }

    @Test func readsStringsUpToTheTerminator() throws {
        let messages = try FitDecoder.decode(file(
            definition([(8, 6, 0x07)]), [0] + Array("Run".utf8) + [0, 0x41, 0x41], [0, 0, 0, 0, 0, 0, 0]))
        #expect(messages.map { $0.string(8) } == ["Run", nil])
        #expect(messages.first?.number(8) == nil)
    }
}

struct DecodedActivityTests {
    @Test func decodedFileCanBeCutIntoLaps() throws {
        func record(_ time: UInt32, metres: UInt32, bpm: UInt8) -> [UInt8] {
            [0] + little(time) + little(metres * 100) + [bpm]
        }
        let data = file(
            definition([timestamp, (5, 4, 0x86), heartRate]),
            record(1000, metres: 0, bpm: 120), record(1100, metres: 400, bpm: 140), record(1300, metres: 800, bpm: 160))
        let activity = try Activity(messages: FitDecoder.decode(data), fileID: "test", name: "Test")
        let laps = IntervalTrack(activity).laps(splits: [400])
        #expect(laps.map(\.time) == [100, 200])
        #expect(laps.map(\.avgHeartRate) == [130, 160])
    }

    @Test func chainedFilesCanBeCutIntoLaps() throws {
        func record(_ time: UInt32, metres: UInt32) -> [UInt8] {
            [0] + little(time) + little(metres * 100)
        }
        let fields: [Field] = [timestamp, (5, 4, 0x86)]
        let data = file(definition(fields), record(1000, metres: 0), record(1100, metres: 500))
            + file(definition(fields), record(1100, metres: 0), record(1300, metres: 400))
        let activity = try Activity(messages: FitDecoder.decode(data), fileID: "test", name: "Test")
        let laps = IntervalTrack(activity).laps(splits: [500])
        #expect(laps.map(\.distance) == [500, 400])
        #expect(laps.map(\.time) == [100, 200])
    }
}
