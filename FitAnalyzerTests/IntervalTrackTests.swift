import Foundation
import Testing
@testable import FitAnalyzer

private func record(at time: Int64, metres: Double?, heartRate: Int64? = nil, speed: Double? = nil) -> FitMessage {
    var fields: [UInt8: FitValue] = [253: .int(time)]
    if let metres { fields[5] = .double(metres * 100) }
    if let heartRate { fields[3] = .int(heartRate) }
    if let speed { fields[6] = .double(speed * 1000) }
    return FitMessage(globalNumber: 20, fields: fields)
}

/// A timer event: type 0 starts the timer, type 4 stops it.
private func timerEvent(at time: Int64, type: Int64) -> FitMessage {
    FitMessage(globalNumber: 21, fields: [253: .int(time), 0: .int(0), 1: .int(type)])
}

private func track(_ messages: [FitMessage]) throws -> IntervalTrack {
    IntervalTrack(try Activity(messages: messages, fileID: "test", name: "Test"))
}

/// 1000 m in 300 s, recorded every 100 m. Heart rate climbs from 100 to 200 bpm
/// and speed from 2 to 3 m/s, so each sample can be told apart.
private func steadyTrack() throws -> IntervalTrack {
    var messages: [FitMessage] = []
    for i in 0...10 {
        let speed = 2 + Double(i) / 10
        messages.append(record(at: Int64(i * 30), metres: Double(i * 100), heartRate: Int64(100 + i * 10), speed: speed))
    }
    return try track(messages)
}

private func isClose(_ a: Double?, _ b: Double) -> Bool {
    guard let a else { return false }
    return abs(a - b) < 1e-6
}

struct LapTests {
    @Test func noSplitsGivesOneLapForTheWholeActivity() throws {
        let laps = try steadyTrack().laps(splits: [])
        #expect(laps.count == 1)
        let lap = try #require(laps.first)
        #expect(lap.id == 1)
        #expect(lap.distance == 1000)
        #expect(lap.time == 300)
        #expect(lap.cumulativeTime == 300)
    }

    @Test func interpolatesTimeBetweenSamples() throws {
        let laps = try steadyTrack().laps(splits: [250, 500])
        #expect(laps.map(\.id) == [1, 2, 3])
        #expect(laps.map(\.distance) == [250, 250, 500])
        #expect(laps.map(\.time) == [75, 75, 150])
        #expect(laps.map(\.cumulativeTime) == [75, 150, 300])
    }

    @Test func averageSpeedsUseLapAndCumulativeTime() throws {
        // 500 m in 100 s, then 500 m in 200 s.
        let laps = try track([
            record(at: 0, metres: 0), record(at: 100, metres: 500), record(at: 300, metres: 1000),
        ]).laps(splits: [500])
        try #require(laps.count == 2)
        #expect(isClose(laps[0].avgSpeed, 5))
        #expect(isClose(laps[1].avgSpeed, 2.5))
        #expect(isClose(laps[0].cumulativeAvgSpeed, 5))
        #expect(isClose(laps[1].cumulativeAvgSpeed, 1000.0 / 300))
    }

    @Test func sampleOnABoundaryBelongsToTheEarlierLap() throws {
        let laps = try steadyTrack().laps(splits: [300])
        try #require(laps.count == 2)
        #expect(laps[0].minHeartRate == 100)
        #expect(laps[0].maxHeartRate == 130)
        #expect(isClose(laps[0].avgHeartRate, 115))
        #expect(isClose(laps[0].maxSpeed, 2.3))
        #expect(laps[1].minHeartRate == 140)
        #expect(laps[1].maxHeartRate == 200)
        #expect(isClose(laps[1].avgHeartRate, 170))
        #expect(isClose(laps[1].maxSpeed, 3))
    }

    @Test func lapBetweenTwoSamplesHasTimeButNoHeartRate() throws {
        let laps = try steadyTrack().laps(splits: [110, 190])
        try #require(laps.count == 3)
        #expect(isClose(laps[1].time, 24))
        #expect(laps[1].avgHeartRate == nil)
        #expect(laps[1].maxSpeed == nil)
    }

    @Test func pausesAreExcluded() throws {
        let laps = try track([
            record(at: 0, metres: 0), record(at: 30, metres: 100),
            record(at: 60, metres: 200), record(at: 90, metres: 300),
            timerEvent(at: 90, type: 4), timerEvent(at: 150, type: 0),
            record(at: 180, metres: 400),
        ]).laps(splits: [200])
        #expect(laps.map(\.time) == [60, 60])
        #expect(laps.map(\.cumulativeTime) == [60, 120])
    }

    @Test func splitsOutsideTheActivityAreIgnored() throws {
        let laps = try steadyTrack().laps(splits: [-5, 0, 500, 1000, 2000])
        #expect(laps.map(\.end) == [500, 1000])
    }

    @Test func samplesWithoutDistanceAreSkipped() throws {
        let laps = try track([
            record(at: 0, metres: 0), record(at: 50, metres: nil), record(at: 100, metres: 400),
        ]).laps(splits: [100])
        #expect(laps.map(\.time) == [25, 75])
    }

    @Test func activityWithoutDistanceHasNoLaps() throws {
        let track = try track([record(at: 0, metres: nil), record(at: 60, metres: nil)])
        #expect(track.totalDistance == 0)
        #expect(track.laps(splits: [100]).isEmpty)
    }
}

/// Files that chain several recordings, which usually each count distance from 0.
struct ChainedRecordingTests {
    /// One recording, sampled every 10 s, with the timer started and stopped at its ends.
    private func recording(_ index: Int, startingAt start: Int64, distances: [Double]) -> [FitMessage] {
        let end = start + Int64(distances.count - 1) * 10
        var messages = [timerEvent(at: start, type: 0)]
        for (i, metres) in distances.enumerated() {
            messages.append(record(at: start + Int64(i) * 10, metres: metres))
        }
        messages.append(timerEvent(at: end, type: 4))
        for i in messages.indices { messages[i].recording = index }
        return messages
    }

    private func distances(from start: Double = 0, to end: Double, by step: Double) -> [Double] {
        Array(stride(from: start, through: end, by: step))
    }

    /// 1000 m at 5 m/s, a 10-minute break, then 600 m at 2.5 m/s.
    @Test(arguments: [0.0, 1000]) // the second recording restarts, or carries on
    func secondRecordingFollowsTheFirst(secondStart: Double) throws {
        let track = try track(
            recording(0, startingAt: 0, distances: distances(to: 1000, by: 50))
                + recording(1, startingAt: 800, distances: distances(from: secondStart, to: secondStart + 600, by: 25)))
        let laps = track.laps(splits: track.splits(every: 400))
        #expect(laps.map(\.distance) == [400, 400, 400, 400])
        #expect(laps.map(\.time) == [80, 80, 120, 160])
    }

    @Test func distanceKeepsAddingUpOverManyRecordings() throws {
        let track = try track((0..<3).flatMap {
            recording($0, startingAt: Int64($0) * 1000, distances: distances(to: 600, by: 25))
        })
        let laps = track.laps(splits: track.splits(every: 600))
        #expect(laps.map(\.distance) == [600, 600, 600])
        #expect(laps.map(\.time) == [240, 240, 240])
    }

    @Test func dipWithinARecordingIsNotARestart() throws {
        #expect(try track(recording(0, startingAt: 0, distances: [0, 50, 49.5, 100])).totalDistance == 100)
    }
}

struct SplitTests {
    @Test func evenSplitsStopBeforeTheEnd() throws {
        #expect(try steadyTrack().splits(every: 250) == [250, 500, 750])
    }

    @Test func shortRemainderIsKeptAsALap() throws {
        #expect(try steadyTrack().splits(every: 300) == [300, 600, 900])
    }

    @Test func sliverAtTheEndIsFoldedIntoThePreviousLap() throws {
        // 990 would leave 10 m, less than a tenth of a lap.
        #expect(try steadyTrack().splits(every: 330) == [330, 660])
    }

    @Test(arguments: [0.0, -100, 1000, 2000])
    func unusableStepsGiveNoSplits(step: Double) throws {
        #expect(try steadyTrack().splits(every: step).isEmpty)
    }

    @Test func recordedLapsBecomeRunningTotals() throws {
        let recorded = [Lap(id: 1, distance: 400), Lap(id: 2), Lap(id: 3, distance: 350), Lap(id: 4, distance: 250)]
        #expect(try steadyTrack().splits(from: recorded) == [400, 750])
    }

    @Test func recordedLapsUnderAMetreAreDropped() throws {
        let recorded = [Lap(id: 1, distance: 400), Lap(id: 2, distance: 0.5), Lap(id: 3, distance: 300)]
        #expect(try steadyTrack().splits(from: recorded) == [400, 700.5])
    }
}

struct SplitEditingTests {
    private let splits: [Double] = [250, 500, 750]

    @Test func combiningRemovesTheSplitsBetweenLaps() throws {
        let track = try steadyTrack()
        #expect(track.combining(splits, laps: 1, through: 2) == [250, 750])
        #expect(track.combining(splits, laps: 0, through: 3) == [])
    }

    @Test(arguments: [(1, 1), (2, 1), (-1, 2), (0, 4)])
    func combiningAnInvalidRangeChangesNothing(first: Int, last: Int) throws {
        #expect(try steadyTrack().combining(splits, laps: first, through: last) == splits)
    }

    @Test func changingALapShiftsLaterLaps() throws {
        let track = try steadyTrack()
        #expect(track.settingDistance(splits, ofLap: 0, to: 300) == [300, 550, 800])
        #expect(track.settingDistance(splits, ofLap: 1, to: 100) == [250, 350, 600])
    }

    @Test func lapsPushedPastTheEndAreDropped() throws {
        #expect(try steadyTrack().settingDistance(splits, ofLap: 0, to: 700) == [700, 950])
    }

    @Test func shorteningTheFinalLapAddsARemainder() throws {
        #expect(try steadyTrack().settingDistance(splits, ofLap: 3, to: 100) == [250, 500, 750, 850])
    }

    @Test func lengtheningTheFinalLapChangesNothing() throws {
        #expect(try steadyTrack().settingDistance(splits, ofLap: 3, to: 400) == splits)
    }

    @Test(arguments: [(0, 0.5), (-1, 100.0), (4, 100.0)])
    func invalidEditsChangeNothing(lap: Int, distance: Double) throws {
        #expect(try steadyTrack().settingDistance(splits, ofLap: lap, to: distance) == splits)
    }
}
