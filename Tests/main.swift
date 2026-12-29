// Checks how laps are cut in chained .fit files (several recordings in one file).
// There is no Xcode test target; build and run from the repository root with:
//
//   swiftc FitAnalyzer/{FitDecoder,Activity,Intervals}.swift Tests/main.swift -o /tmp/fit-tests && /tmp/fit-tests

import Foundation

// MARK: Building synthetic FIT files

func little(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> ($0 * 8) & 0xFF) } }

/// One recording: a record every 10 s, with the timer started at the first and
/// stopped at the last. Distances are in metres.
func recording(startingAt start: Int, distances: [Double]) -> [UInt8] {
    var body: [UInt8] = []
    // Local 0 = event (21): timestamp, event, event type.
    body += [0x40, 0, 0, 21, 0, 3, 253, 4, 0x86, 0, 1, 0, 1, 1, 0]
    // Local 1 = record (20): timestamp, distance (cm).
    body += [0x41, 0, 0, 20, 0, 2, 253, 4, 0x86, 5, 4, 0x86]
    body += [0] + little(start, 4) + [0, 0]
    for (i, distance) in distances.enumerated() {
        body += [1] + little(start + i * 10, 4) + little(Int((distance * 100).rounded()), 4)
    }
    body += [0] + little(start + (distances.count - 1) * 10, 4) + [0, 4]
    // The decoder doesn't check CRCs, so they are left as 0.
    var file: [UInt8] = [12, 0x10, 0, 0]
    file += little(body.count, 4)
    file += Array(".FIT".utf8)
    file += body
    file += [0, 0]
    return file
}

func track(_ recordings: [UInt8]...) throws -> IntervalTrack {
    let messages = try FitDecoder.decode(Data(recordings.flatMap { $0 }))
    return IntervalTrack(try Activity(messages: messages, name: "test"))
}

// MARK: Checks

var failures = 0

func check(_ name: String, _ actual: [Double], _ expected: [Double]) {
    let ok = actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) < 0.01 }
    print(ok ? "ok    \(name)" : "FAIL  \(name): got \(actual), expected \(expected)")
    if !ok { failures += 1 }
}

func checkLaps(_ name: String, _ track: IntervalTrack, every step: Double, distances: [Double], times: [Double]) {
    let laps = track.laps(splits: track.splits(every: step))
    check("\(name): lap distances", laps.map(\.distance), distances)
    check("\(name): lap times", laps.map(\.time), times)
}

let start = 1_000_000_000
// 1000 m at 5 m/s, then after a 10-minute break 600 m at 2.5 m/s.
let first = recording(startingAt: start, distances: stride(from: 0, through: 1000, by: 50).map { $0 })
let second = recording(startingAt: start + 800, distances: stride(from: 0, through: 600, by: 25).map { $0 })
let continued = recording(startingAt: start + 800, distances: stride(from: 1000, through: 1600, by: 25).map { $0 })

checkLaps("single recording", try track(first), every: 500, distances: [500, 500], times: [100, 100])
checkLaps("distance restarts", try track(first, second), every: 400,
          distances: [400, 400, 400, 400], times: [80, 80, 120, 160])
checkLaps("distance carries on", try track(first, continued), every: 400,
          distances: [400, 400, 400, 400], times: [80, 80, 120, 160])
let threeLegs = (0..<3).map { leg in
    recording(startingAt: start + leg * 1000, distances: stride(from: 0, through: 600, by: 25).map { $0 })
}
checkLaps("three recordings", try track(threeLegs[0], threeLegs[1], threeLegs[2]), every: 600,
          distances: [600, 600, 600], times: [240, 240, 240])
// A dip inside one recording is noise, not a restart.
check("dip within a recording: total", [try track(recording(startingAt: start, distances: [0, 50, 49.9, 100])).totalDistance], [100])

print(failures == 0 ? "All checks passed." : "\(failures) checks failed.")
exit(failures == 0 ? 0 : 1)
