import Foundation
import Testing
@testable import FitAnalyzer

private func activity(detail: String, streams: String, laps: String = "[]") throws -> Activity {
    try Activity(strava: decodeStrava(detail), laps: decodeStrava(laps), streams: decodeStrava(streams))
}

private let runDetail = #"""
{"id": 42, "name": "Lunch Run", "sport_type": "Run", "type": "Run", "start_date": "2026-12-01T18:00:00Z",
 "distance": 60, "moving_time": 20, "elapsed_time": 30, "total_elevation_gain": 12, "calories": 250,
 "average_heartrate": 150, "max_heartrate": 171, "average_cadence": 85, "max_speed": 4}
"""#

/// Six samples five seconds apart, standing still between 10 s and 20 s.
private let runStreams = #"""
{"time": {"data": [0, 5, 10, 15, 20, 30], "series_type": "distance", "original_size": 6, "resolution": "high"},
 "distance": {"data": [0, 15, 30, 30, 30, 60]},
 "latlng": {"data": [[41.5, -93.6], [41.51, -93.61], [41.52, -93.62], [41.52, -93.62], [41.52, -93.62], [41.53, -93.63]]},
 "altitude": {"data": [290, 291, 292, 292, 292, 295]},
 "velocity_smooth": {"data": [0, 3, 3, 0, 0, 3]},
 "heartrate": {"data": [120, 140, 150, null, 150, 170]},
 "cadence": {"data": [80, 85, 86, 0, 0, 88]},
 "moving": {"data": [false, true, true, false, false, true]}}
"""#

struct StravaActivityTests {
    @Test func buildsSamplesFromStreams() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.samples.count == 6)
        #expect(activity.samples.map(\.elapsed) == [0, 5, 10, 15, 20, 30])
        #expect(activity.samples.compactMap(\.distance) == [0, 15, 30, 30, 30, 60])
        #expect(activity.samples[1].latitude == 41.51)
        #expect(activity.samples[1].longitude == -93.61)
        #expect(activity.samples[5].altitude == 295)
        #expect(activity.samples[1].speed == 3)
        #expect(activity.hasRoute)
        let start = try #require(activity.startTime)
        #expect(activity.samples[2].time == start.addingTimeInterval(10))
    }

    @Test func standingStillIsLeftOutOfMovingTime() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.samples.map(\.moving) == [0, 5, 10, 10, 10, 20])
        #expect(activity.movingTime == 20)
        #expect(activity.elapsedTime == 30)
        #expect(activity.avgSpeed == 3)
    }

    @Test func gapsInAStreamBecomeMissingValues() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.samples[3].heartRate == nil)
        #expect(activity.samples[4].heartRate == 150)
    }

    @Test func runningCadenceIsDoubledToStepsPerMinute() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.samples[1].cadence == 170)
        #expect(activity.avgCadence == 170)
    }

    @Test func cyclingCadenceIsLeftAlone() throws {
        let detail = #"{"id": 7, "name": "Ride", "sport_type": "Ride", "average_cadence": 85}"#
        let streams = #"{"time": {"data": [0, 1]}, "cadence": {"data": [84, 86]}, "watts": {"data": [200, 220]}}"#
        let activity = try activity(detail: detail, streams: streams)
        #expect(activity.samples.compactMap(\.cadence) == [84, 86])
        #expect(activity.avgCadence == 85)
        #expect(activity.avgPower == 210)
        #expect(activity.maxPower == 220)
        #expect(!activity.hasRoute)
    }

    @Test func summaryComesFromStravasTotals() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.name == "Lunch Run")
        #expect(activity.distance == 60)
        #expect(activity.ascent == 12)
        #expect(activity.calories == 250)
        #expect(activity.avgHeartRate == 150)
        #expect(activity.maxHeartRate == 171)
        #expect(activity.maxSpeed == 3)
        #expect(activity.sport.name == "Running")
    }

    @Test func keepsItsStravaIdentity() throws {
        let activity = try activity(detail: runDetail, streams: runStreams)
        #expect(activity.stravaID == 42)
        #expect(activity.fileID == "strava-42")
        #expect(activity.stravaURL?.absoluteString == "https://www.strava.com/activities/42")
    }

    @Test func lapsUseMovingTime() throws {
        let laps = #"""
        [{"distance": 30, "moving_time": 10, "elapsed_time": 20, "average_heartrate": 140, "total_elevation_gain": 2},
         {"distance": 30, "moving_time": 10, "elapsed_time": 10, "average_watts": 0}]
        """#
        let activity = try activity(detail: runDetail, streams: runStreams, laps: laps)
        #expect(activity.laps.map(\.id) == [1, 2])
        #expect(activity.laps.map(\.time) == [10, 10])
        #expect(activity.laps.map(\.avgSpeed) == [3, 3])
        #expect(activity.laps[0].avgHeartRate == 140)
        #expect(activity.laps[0].ascent == 2)
        #expect(activity.laps[1].avgPower == nil)
    }

    @Test func worksWithTheIntervalsTab() throws {
        let track = IntervalTrack(try activity(detail: runDetail, streams: runStreams))
        let laps = track.laps(splits: [30])
        #expect(laps.map(\.distance) == [30, 30])
        // The pause falls at the 30 m mark and counts toward neither lap.
        #expect(laps.map(\.time) == [10, 10])
    }

    @Test func noTimeStreamMeansNoData() {
        #expect(throws: StravaError.noData) { try activity(detail: #"{"id": 1}"#, streams: "{}") }
    }

    @Test func mapsStravaSportTypes() {
        #expect(Sport(stravaType: "TrailRun").name == "Running")
        #expect(Sport(stravaType: "VirtualRide").name == "Cycling")
        #expect(Sport(stravaType: "Hike").name == "Hiking")
        #expect(Sport(stravaType: "NordicSki").name == "Nordic Ski")
        #expect(Sport(stravaType: nil).name == "Activity")
        #expect(Sport.stravaSubSportName(type: "TrailRun", trainer: false) == "Trail")
        #expect(Sport.stravaSubSportName(type: "Run", trainer: true) == "Treadmill")
        #expect(Sport.stravaSubSportName(type: "Ride", trainer: true) == "Indoor")
        #expect(Sport.stravaSubSportName(type: "Run", trainer: false) == nil)
    }
}
