import Foundation
import Testing
@testable import FitAnalyzer

private func record(at time: Int64, metres: Double?, heartRate: Int64? = nil) -> FitMessage {
    var fields: [UInt8: FitValue] = [253: .int(time)]
    if let metres { fields[5] = .double(metres * 100) }
    if let heartRate { fields[3] = .int(heartRate) }
    return FitMessage(globalNumber: 20, fields: fields)
}

private func timerEvent(at time: Int64, type: Int64) -> FitMessage {
    FitMessage(globalNumber: 21, fields: [253: .int(time), 0: .int(0), 1: .int(type)])
}

private func lap(start: Int64, seconds: Double, moving: Double? = nil, metres: Double) -> FitMessage {
    FitMessage(globalNumber: 19, fields: [
        2: .int(start), 7: .double(seconds * 1000), 8: .double((moving ?? seconds) * 1000), 9: .double(metres * 100),
    ])
}

private func session(sport: Int64 = 1, start: Int64 = 1000, seconds: Double, moving: Double, metres: Double) -> FitMessage {
    FitMessage(globalNumber: 18, fields: [
        2: .int(start), 5: .int(sport), 7: .double(seconds * 1000), 8: .double(moving * 1000), 9: .double(metres * 100),
    ])
}

private func activity(_ messages: [FitMessage]) throws -> Activity {
    try Activity(messages: messages, fileID: "test", name: "Test")
}

/// One record a second from 1000: speeds in m/s, each held for a number of seconds.
private func run(_ stretches: [(seconds: Int, speed: Double)], heartRate: (Double) -> Int64 = { $0 > 0 ? 150 : 100 }) -> [FitMessage] {
    var time: Int64 = 1000, metres = 0.0
    var messages = [record(at: time, metres: 0, heartRate: 150)]
    for stretch in stretches {
        for _ in 0..<stretch.seconds {
            time += 1
            metres += stretch.speed
            messages.append(record(at: time, metres: metres, heartRate: heartRate(stretch.speed)))
        }
    }
    return messages
}

struct StoppedTimeTests {
    /// 100 s running, 60 s standing, 100 s running, 45 s standing.
    private let stopAndGo = run([(100, 3), (60, 0), (100, 3), (45, 0)])

    @Test func removingTheEndLeavesTheRestAlone() throws {
        let original = try activity(stopAndGo)
        let trimmed = StoppedTime.trim(original, .end)
        #expect(trimmed.elapsedTime == 260)
        #expect(trimmed.movingTime == 260)
        #expect(trimmed.samples.count == 261)
        #expect(trimmed.samples.map(\.elapsed) == Array(original.samples.map(\.elapsed).prefix(261)))
        #expect(trimmed.distance == 600)
        #expect(trimmed.startTime == original.startTime)
    }

    @Test func removingEverywhereClosesTheGaps() throws {
        let original = try activity(stopAndGo)
        let trimmed = StoppedTime.trim(original, .all)
        #expect(trimmed.elapsedTime == 200)
        #expect(trimmed.movingTime == 200)
        #expect(trimmed.distance == 600)
        #expect(trimmed.avgSpeed == 3)
        #expect(trimmed.avgHeartRate == 150)
        #expect(trimmed.samples.map(\.elapsed) == (0...200).map(Double.init))
        #expect(trimmed.samples.last?.time == original.samples[0].time.addingTimeInterval(200))
    }

    @Test func lapsKeepTheirDistancesAndLoseTheirStops() throws {
        let trimmed = StoppedTime.trim(try activity(stopAndGo), .all)
        let laps = IntervalTrack(trimmed).laps(splits: [300, 450])
        #expect(laps.map(\.distance) == [300, 150, 150])
        #expect(laps.map(\.time) == [100, 50, 50])
    }

    @Test func pausesAreRemovedEverywhere() throws {
        let trimmed = StoppedTime.trim(try activity([
            record(at: 1000, metres: 0), record(at: 1050, metres: 150),
            timerEvent(at: 1050, type: 4), timerEvent(at: 1350, type: 0),
            record(at: 1350, metres: 150), record(at: 1400, metres: 300),
            session(seconds: 400, moving: 100, metres: 300),
        ]), .all)
        #expect(trimmed.elapsedTime == 100)
        #expect(trimmed.movingTime == 100)
        #expect(trimmed.samples.map(\.elapsed) == [0, 50, 100])
        #expect(trimmed.samples.compactMap(\.distance) == [0, 150, 300])
    }

    @Test func earlierPausesSurviveRemovingTheEnd() throws {
        let trimmed = StoppedTime.trim(try activity([
            record(at: 1000, metres: 0), record(at: 1050, metres: 150),
            timerEvent(at: 1050, type: 4), timerEvent(at: 1350, type: 0),
            record(at: 1400, metres: 300), record(at: 1500, metres: 300),
            session(seconds: 500, moving: 200, metres: 300),
        ]), .end)
        #expect(trimmed.elapsedTime == 400)
        #expect(trimmed.movingTime == 100)
    }

    @Test func aPauseAfterTheLastRecordCountsAsTheEnd() throws {
        // Paused at the finish, saved ten minutes later.
        let messages = run([(100, 3)]) + [session(seconds: 700, moving: 100, metres: 300)]
        let original = try activity(messages)
        #expect(original.elapsedTime == 700)
        let trimmed = StoppedTime.trim(original, .end)
        #expect(trimmed.elapsedTime == 100)
        #expect(trimmed.movingTime == 100)
        #expect(trimmed.samples.count == original.samples.count)
    }

    @Test func standingAtTheStartMovesTheStartLater() throws {
        let original = try activity(run([(30, 0), (100, 3)]))
        let trimmed = StoppedTime.trim(original, .all)
        #expect(trimmed.elapsedTime == 100)
        #expect(trimmed.startTime == original.samples[30].time)
        #expect(trimmed.samples.first?.elapsed == 0)
    }

    @Test func driftWhileStandingIsStillAStop() throws {
        // 2 m of GPS wander in one second, halfway through a minute's stop.
        let trimmed = StoppedTime.trim(try activity(run([(100, 3), (30, 0), (1, 2), (30, 0), (100, 3)])), .all)
        #expect(trimmed.elapsedTime == 200)
        #expect(trimmed.distance == 602)
    }

    @Test func shortHesitationsAndSlowWalkingAreKept() throws {
        let original = try activity(run([(100, 3), (6, 0), (100, 0.6), (50, 3)]))
        #expect(StoppedTime.trim(original, .all).timeline == nil)
        #expect(StoppedTime.trim(original, .end).elapsedTime == original.elapsedTime)
    }

    @Test func slowPoolLengthsAreNotStops() throws {
        // Distance only moves at the end of each 60-second length.
        let messages = (0...180).map { record(at: 1000 + Int64($0), metres: Double($0 / 60 * 25)) }
        let original = try activity(messages + [session(sport: 5, seconds: 180, moving: 180, metres: 75)])
        #expect(StoppedTime.trim(original, .all).timeline == nil)
    }

    @Test func activitiesWithoutDistanceOnlyLosePauses() throws {
        let original = try activity((0...60).map { record(at: 1000 + Int64($0), metres: nil) })
        #expect(StoppedTime.trim(original, .all).timeline == nil)
    }

    @Test func standingTheWholeTimeChangesNothing() throws {
        let original = try activity(run([(1, 1), (0, 0)]) + (2...60).map { record(at: 1000 + $0, metres: 1) })
        #expect(StoppedTime.trim(original, .none).samples.count == original.samples.count)
        #expect(StoppedTime.trim(try activity([record(at: 1000, metres: 0)]), .all).samples.count == 1)
    }

    @Test func recordedLapsFollowTheTrim() throws {
        let laps = [
            lap(start: 1000, seconds: 160, metres: 300), // ends with the stop
            lap(start: 1160, seconds: 100, metres: 300),
            lap(start: 1260, seconds: 45, metres: 0),    // nothing but standing
        ]
        let original = try activity(stopAndGo + laps)
        #expect(original.laps.map(\.start) == [0, 160, 260])

        let all = StoppedTime.trim(original, .all)
        #expect(all.laps.map(\.time) == [100, 100])
        #expect(all.laps.map(\.start) == [0, 100])
        #expect(all.laps.map(\.distance) == [300, 300])
        #expect(all.laps.map(\.avgSpeed) == [3, 3])

        let end = StoppedTime.trim(original, .end)
        #expect(end.laps.map(\.time) == [160, 100])
        #expect(end.laps.map(\.id) == [1, 2])
    }

    @Test func eachChoiceReportsWhatItRemoves() throws {
        let edit = ActivityEdit(try activity(stopAndGo), mode: .end)
        #expect(edit.removable == [.end: 45, .all: 105])
        #expect(edit.activity.elapsedTime == 260)
    }

    @Test func choicesAreRememberedPerFile() throws {
        let name = "StoppedTimeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var trims = SavedTrims(defaults: defaults)
        trims["a"] = .end
        trims["b"] = .all
        trims["b"] = .none
        let reloaded = SavedTrims(defaults: defaults)
        #expect(reloaded["a"] == .end)
        #expect(reloaded["b"] == .none)
    }
}
