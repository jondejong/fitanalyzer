import Foundation

/// An activity as Strava's API describes it. The activity list fills in only
/// some of these; the detail call fills in the rest.
struct StravaActivity: Decodable, Identifiable, Sendable {
    let id: Int64
    var name: String?
    var sportType: String?
    var type: String?
    var startDate: Date?
    var distance: Double?            // m
    var movingTime: Double?          // s
    var elapsedTime: Double?         // s
    var totalElevationGain: Double?  // m
    var calories: Double?
    var maxSpeed: Double?            // m/s
    var averageHeartrate: Double?
    var maxHeartrate: Double?
    var averageWatts: Double?
    var maxWatts: Double?
    var averageCadence: Double?
    var trainer: Bool?
    var manual: Bool?
    var description: String?
    var visibility: String?

    var sport: Sport { Sport(stravaType: sportType ?? type) }
    var webURL: URL { Activity.stravaURL(id: id) }
}

/// What an imported activity remembers of its original on Strava.
struct StravaDetails: Sendable {
    var sportType: String?
    var description: String?
    var visibility: String?
    var trainer = false
}

struct StravaLap: Decodable, Sendable {
    var startDate: Date?
    var distance: Double?
    var movingTime: Double?
    var elapsedTime: Double?
    var averageHeartrate: Double?
    var averageWatts: Double?
    var totalElevationGain: Double?
}

/// The recorded track, one array per measurement. All arrays have the same
/// length and the same index means the same moment in each.
struct StravaStreams: Decodable, Sendable {
    struct Series<Value: Decodable & Sendable>: Decodable, Sendable {
        var data: [Value?]
    }

    var time: Series<Double>?            // s since the start
    var distance: Series<Double>?        // m
    var latlng: Series<[Double]>?
    var altitude: Series<Double>?        // m
    var velocitySmooth: Series<Double>?  // m/s
    var heartrate: Series<Double>?
    var cadence: Series<Double>?         // rpm; one leg only for foot sports
    var watts: Series<Double>?
    var moving: Series<Bool>?

    static let keys = "time,distance,latlng,altitude,velocity_smooth,heartrate,cadence,watts,moving"
}

extension Sport {
    /// Maps Strava's `sport_type` (or the older `type`), e.g. "TrailRun".
    init(stravaType: String?) {
        switch stravaType {
        case "Run", "TrailRun", "VirtualRun":
            self = .running
        case "Ride", "VirtualRide", "MountainBikeRide", "GravelRide", "EBikeRide", "EMountainBikeRide",
             "Handcycle", "Velomobile":
            self = .cycling
        case "Swim":
            self = .swimming
        case "Walk":
            self = .walking
        case "Hike":
            self = .hiking
        case let name?:
            // "NordicSki" -> "Nordic Ski"
            var spaced = ""
            for character in name {
                if character.isUppercase, !spaced.isEmpty { spaced.append(" ") }
                spaced.append(character)
            }
            self = .other(spaced)
        case nil:
            self = .other("Activity")
        }
    }

    /// The sport's number in FIT files, where it has a common one.
    var fitCode: Int? {
        switch self {
        case .running: return 1
        case .cycling: return 2
        case .swimming: return 5
        case .walking: return 11
        case .hiking: return 17
        case .other: return nil
        }
    }

    static func fitSubSportCode(stravaType: String?, trainer: Bool) -> Int? {
        switch stravaType {
        case "TrailRun": return 3
        case "VirtualRun", "VirtualRide": return 58
        case "MountainBikeRide", "EMountainBikeRide": return 8
        case "GravelRide": return 46
        case "Run" where trainer: return 1
        case "Ride" where trainer: return 6
        default: return nil
        }
    }

    static func stravaSubSportName(type: String?, trainer: Bool) -> String? {
        switch type {
        case "TrailRun": return "Trail"
        case "VirtualRun", "VirtualRide": return "Virtual"
        case "MountainBikeRide", "EMountainBikeRide": return "Mountain"
        case "GravelRide": return "Gravel"
        case "Run" where trainer: return "Treadmill"
        default: return trainer ? "Indoor" : nil
        }
    }
}

extension Activity {
    static func stravaURL(id: Int64) -> URL {
        URL(string: "https://www.strava.com/activities/\(id)")!
    }

    /// The activity's page on Strava, where the original file can be exported.
    var stravaURL: URL? { stravaID.map(Activity.stravaURL) }

    /// The ID saved laps are stored under, so they return when the activity is imported again.
    static func fileID(stravaID: Int64) -> String { "strava-\(stravaID)" }

    /// Builds an activity from Strava's data instead of a FIT file.
    ///
    /// Strava reports pauses as a moving / not moving flag per sample rather than
    /// the timer stops a FIT file has, so moving times can differ a little from the
    /// same activity opened from its file.
    init(strava detail: StravaActivity, laps stravaLaps: [StravaLap], streams: StravaStreams) throws {
        guard let times = streams.time?.data, !times.isEmpty else { throw StravaError.noData }
        let type = detail.sportType ?? detail.type
        let sport = Sport(stravaType: type)
        // Strava counts one leg for foot sports; double it to get steps per minute.
        let cadenceScale: Double = sport.isFootSport ? 2 : 1
        let start = detail.startDate ?? Date(timeIntervalSince1970: 0)

        func value<T>(_ series: StravaStreams.Series<T>?, _ index: Int) -> T? {
            guard let data = series?.data, index < data.count else { return nil }
            return data[index]
        }

        var samples: [Sample] = []
        samples.reserveCapacity(times.count)
        let first = times.compactMap { $0 }.first ?? 0
        var previous = first
        var moving = 0.0
        for (index, time) in times.enumerated() {
            guard let time else { continue }
            // A sample flagged as not moving ends a stretch spent standing still.
            if value(streams.moving, index) ?? true { moving += max(0, time - previous) }
            previous = time
            var sample = Sample(id: samples.count, time: start.addingTimeInterval(time), elapsed: time - first)
            sample.moving = moving
            if let position = value(streams.latlng, index), position.count == 2 {
                sample.latitude = position[0]
                sample.longitude = position[1]
            }
            sample.altitude = value(streams.altitude, index)
            sample.heartRate = value(streams.heartrate, index)
            sample.cadence = value(streams.cadence, index).map { $0 * cadenceScale }
            sample.distance = value(streams.distance, index)
            sample.speed = value(streams.velocitySmooth, index)
            sample.power = value(streams.watts, index)
            samples.append(sample)
        }
        guard !samples.isEmpty else { throw StravaError.noData }

        func mean(_ key: (Sample) -> Double?) -> Double? {
            let values = samples.compactMap(key)
            return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        func peak(_ key: (Sample) -> Double?) -> Double? { samples.compactMap(key).max() }
        func nonZero(_ value: Double?) -> Double? { value == 0 ? nil : value }

        self.fileID = Activity.fileID(stravaID: detail.id)
        self.stravaID = detail.id
        self.stravaDetails = StravaDetails(sportType: type, description: detail.description,
                                           visibility: detail.visibility, trainer: detail.trainer ?? false)
        self.name = detail.name ?? "Strava Activity"
        self.sportCode = sport.fitCode
        self.subSportCode = Sport.fitSubSportCode(stravaType: type, trainer: detail.trainer ?? false)
        self.sport = sport
        self.subSport = Sport.stravaSubSportName(type: type, trainer: detail.trainer ?? false)
        self.startTime = detail.startDate
        self.samples = samples

        distance = detail.distance ?? samples.last(where: { $0.distance != nil })?.distance
        elapsedTime = detail.elapsedTime ?? samples.last?.elapsed
        movingTime = detail.movingTime ?? samples.last?.moving ?? elapsedTime
        calories = nonZero(detail.calories)
        ascent = nonZero(detail.totalElevationGain)
        if let distance, let movingTime, distance > 0, movingTime > 0 {
            avgSpeed = distance / movingTime
        }
        maxSpeed = peak(\.speed) ?? detail.maxSpeed
        avgHeartRate = detail.averageHeartrate ?? mean(\.heartRate)
        maxHeartRate = detail.maxHeartrate ?? peak(\.heartRate)
        avgPower = nonZero(detail.averageWatts ?? mean(\.power))
        maxPower = nonZero(detail.maxWatts ?? peak(\.power))
        avgCadence = detail.averageCadence.map { $0 * cadenceScale } ?? mean(\.cadence)
        maxCadence = peak(\.cadence)

        let firstSample = samples[0].time
        var nextStart = 0.0
        laps = stravaLaps.enumerated().map { index, source in
            var lap = Lap(id: index + 1)
            lap.elapsed = source.elapsedTime
            if let date = source.startDate { nextStart = max(0, date.timeIntervalSince(firstSample)) }
            lap.start = nextStart
            nextStart += source.elapsedTime ?? source.movingTime ?? 0
            lap.time = source.movingTime ?? source.elapsedTime
            lap.distance = source.distance
            if let d = lap.distance, let t = lap.time, d > 0, t > 0 {
                lap.avgSpeed = d / t
            }
            lap.avgHeartRate = source.averageHeartrate
            lap.avgPower = nonZero(source.averageWatts)
            lap.ascent = nonZero(source.totalElevationGain)
            return lap
        }
    }
}
