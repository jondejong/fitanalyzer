import Foundation
import Testing
@testable import FitAnalyzer

private func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
}

private func fitFile(_ body: [UInt8]) -> Data {
    var bytes: [UInt8] = [14, 0x20, 0, 0]
    bytes += little(UInt32(body.count))
    bytes += Array(".FIT".utf8)
    bytes += [0, 0]
    bytes += body
    bytes += [0, 0]
    return Data(bytes)
}

/// A recording with a temperature and a developer field, which the app itself ignores:
/// 60 s at 3 m/s, 30 s standing, 60 s at 3 m/s, 20 s standing.
private func recording(start: UInt32 = 1_100_000_000) -> Data {
    var body: [UInt8] = []
    body += [0x40, 0, 0, 0, 0, 3, 0, 1, 0x00, 1, 2, 0x84, 3, 4, 0x8C]        // file_id
    body += [0, 4]
    body += little(UInt16(1))
    body += little(UInt32(987_654))
    body += [0x41, 0, 0, 12, 0, 2, 0, 1, 0x00, 1, 1, 0x00] + [1, 1, 3] as [UInt8] // sport: trail running
    body += [0x62, 0, 0, 20, 0, 4, 253, 4, 0x86, 5, 4, 0x86, 3, 1, 0x02, 13, 1, 0x01, 1, 0, 2, 0]
    var metres: UInt32 = 0
    for second in 0...UInt32(170) {
        if (1...60).contains(second) || (91...150).contains(second) { metres += 3 }
        body.append(2)
        body += little(start + second)
        body += little(metres * 100)
        body += [UInt8(100 + second / 2), UInt8(bitPattern: -5)]
        body += little(UInt16(second))
    }
    return fitFile(body)
}

private func open(_ data: Data) throws -> Activity {
    var activity = try Activity(messages: FitDecoder.decode(data), fileID: "test", name: "Test")
    activity.fitData = data
    return activity
}

struct FitEncoderTests {
    @Test func checksumsMatchTheFormat() throws {
        // The usual check value for this CRC.
        #expect(FitEncoder.checksum(Array("123456789".utf8)) == 0xBB3D)
        let bytes = [UInt8](try FitEncoder.encode(open(recording())))
        // Running it over data followed by its own checksum gives zero.
        #expect(FitEncoder.checksum(Array(bytes.prefix(14))) == 0)
        #expect(FitEncoder.checksum(bytes) == 0)
    }

    @Test func anUneditedActivityComesBackTheSame() throws {
        let original = try open(recording())
        let copy = try open(FitEncoder.encode(original))
        #expect(copy.samples.map(\.time) == original.samples.map(\.time))
        #expect(copy.samples.map(\.distance) == original.samples.map(\.distance))
        #expect(copy.samples.map(\.heartRate) == original.samples.map(\.heartRate))
        #expect(copy.distance == 360)
        #expect(copy.elapsedTime == 170)
        #expect(copy.movingTime == 170)
        #expect(copy.title == "Running · Trail")
        #expect(copy.laps.count == 1)
    }

    @Test(arguments: [(TrimMode.end, 150.0), (.all, 120.0)])
    func trimmedActivitiesSurviveTheTrip(mode: TrimMode, seconds: Double) throws {
        let trimmed = StoppedTime.trim(try open(recording()), mode)
        let copy = try open(FitEncoder.encode(trimmed))
        #expect(copy.elapsedTime == seconds)
        #expect(copy.movingTime == seconds)
        #expect(copy.distance == 360)
        #expect(copy.samples.map(\.elapsed) == trimmed.samples.map(\.elapsed))
        #expect(copy.samples.map(\.heartRate) == trimmed.samples.map(\.heartRate))
        #expect(StoppedTime.trim(copy, .end).timeline == nil)
    }

    @Test func measurementsTheAppIgnoresAreKept() throws {
        let trimmed = StoppedTime.trim(try open(recording()), .all)
        let data = try FitEncoder.encode(trimmed)
        let messages = try FitDecoder.decode(data)
        let records = messages.filter { $0.globalNumber == 20 }
        #expect(records.count == 121)
        #expect(records.allSatisfy { $0.number(13) == -5 })
        // The developer field held each record's original second.
        let bytes = [UInt8](data)
        let seconds = records.compactMap { $0.raw.map { Int(bytes[$0.range.upperBound - 2]) } }
        let expected: [Int] = Array(0...60) + Array(91...150)
        #expect(seconds == expected)
        #expect(messages.first?.globalNumber == 0)
        #expect(messages.first?.number(3) == 987_654)
    }

    @Test func customLapsBecomeTheFilesLaps() throws {
        let trimmed = StoppedTime.trim(try open(recording()), .all)
        let copy = try open(FitEncoder.encode(trimmed, splits: [90, 270]))
        #expect(copy.laps.map(\.distance) == [90, 180, 90])
        #expect(copy.laps.map(\.time) == [30, 60, 30])
        #expect(copy.laps.map(\.start) == [0, 30, 90])
    }

    @Test func pausesAreWrittenAsTimerStops() throws {
        func event(_ time: Int64, _ type: Int64) -> FitMessage {
            FitMessage(globalNumber: 21, fields: [253: .int(time), 0: .int(0), 1: .int(type)])
        }
        func record(_ time: Int64, _ metres: Double) -> FitMessage {
            FitMessage(globalNumber: 20, fields: [253: .int(time), 5: .double(metres * 100)])
        }
        let original = try Activity(messages: [
            record(1000, 0), record(1050, 150), event(1050, 4), event(1350, 0), record(1360, 180), record(1400, 300),
        ], fileID: "test", name: "Test")
        let copy = try open(FitEncoder.encode(original))
        #expect(copy.samples.map(\.moving) == original.samples.map(\.moving))
        #expect(copy.samples.map(\.moving) == [0, 50, 60, 100])
    }

    @Test func compressedTimestampsBecomeFullOnes() throws {
        var body: [UInt8] = [0x40, 0, 0, 20, 0, 2, 253, 4, 0x86, 5, 4, 0x86]
        body.append(0)
        body += little(UInt32(1_100_000_000))
        body += little(UInt32(0))
        body += [0x41, 0, 0, 20, 0, 1, 5, 4, 0x86]
        let base = UInt32(1_100_000_000) & 0x1F
        for second in 1...UInt32(20) {
            body.append(0xA0 | UInt8((base + second) & 0x1F))
            body += little(second * 300)
        }
        let original = try open(fitFile(body))
        let copy = try open(FitEncoder.encode(original))
        #expect(copy.samples.map(\.elapsed) == (0...20).map(Double.init))
        #expect(copy.samples.last?.distance == 60)
    }

    @Test func joinedRecordingsAreWrittenAsOne() throws {
        let original = try open(recording() + recording(start: 1_100_001_000))
        let copy = try open(FitEncoder.encode(original))
        #expect(copy.samples.map(\.time) == original.samples.map(\.time))
        #expect(copy.samples.last?.distance == 720)
        #expect(copy.distance == 720)
    }

    @Test func activitiesFromStravaCanBeExported() throws {
        let original = try Activity(
            strava: decodeStrava(#"{"id": 42, "name": "Lunch", "sport_type": "TrailRun", "start_date": "2026-12-01T18:00:00Z"}"#),
            laps: [],
            streams: decodeStrava(#"""
            {"time": {"data": [0, 5, 10, 40, 45]}, "distance": {"data": [0, 15, 30, 30, 45]},
             "latlng": {"data": [[41.5, -93.6], [41.51, -93.61], [41.52, -93.62], [41.52, -93.62], [41.53, -93.63]]},
             "altitude": {"data": [290, 291, 292, 292, 295]}, "cadence": {"data": [80, 85, 86, 0, 88]},
             "heartrate": {"data": [120, 140, null, 150, 170]}, "moving": {"data": [true, true, true, false, true]}}
            """#))
        let copy = try open(FitEncoder.encode(original))
        #expect(copy.title == "Running · Trail")
        #expect(copy.startTime == original.startTime)
        #expect(copy.samples.map(\.moving) == [0, 5, 10, 10, 15])
        #expect(copy.samples.map(\.heartRate) == [120, 140, nil, 150, 170])
        #expect(copy.samples.map(\.cadence) == [160, 170, 172, 0, 176])
        #expect(copy.samples.map(\.altitude) == [290, 291, 292, 292, 295])
        let latitude = try #require(copy.samples.last?.latitude)
        #expect(abs(latitude - 41.53) < 1e-6)
    }

    @Test func nothingRecordedCannotBeExported() throws {
        let empty = try Activity(messages: [FitMessage(globalNumber: 18, fields: [7: .int(1000)])], fileID: "test", name: "Test")
        #expect(throws: FitExportError.nothingToExport) { try FitEncoder.encode(empty) }
    }
}
