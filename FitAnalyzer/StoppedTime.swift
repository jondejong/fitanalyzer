import Foundation

/// How much stopped time to take out of an activity.
enum TrimMode: String, CaseIterable, Identifiable, Sendable {
    case none, end, all
    var id: String { rawValue }
}

/// Maps times in the original recording to times in the trimmed one, both in
/// seconds after their first sample.
struct Timeline: Sendable {
    fileprivate(set) var original: [TimeInterval]
    fileprivate(set) var trimmed: [TimeInterval]

    func map(_ time: TimeInterval) -> TimeInterval { Self.interpolate(time, from: original, to: trimmed) }

    /// Linear interpolation, held at the first and last value outside the range.
    fileprivate static func interpolate(_ x: Double, from xs: [Double], to ys: [Double]) -> Double {
        guard let first = xs.first, let last = xs.last else { return x }
        if x <= first { return ys[0] }
        if x >= last { return ys[ys.count - 1] }
        var low = 0, high = xs.count - 1 // xs[low] <= x < xs[high]
        while high - low > 1 {
            let mid = (low + high) / 2
            if xs[mid] <= x { low = mid } else { high = mid }
        }
        return ys[low] + (ys[high] - ys[low]) * (x - xs[low]) / (xs[high] - xs[low])
    }
}

/// Finds and removes the time an activity spent stopped: pauses, and standing
/// still while the timer kept running.
enum StoppedTime {
    /// Standing still means covering ground slower than this (m/s)...
    static let speedLimit = 0.3
    /// ...for at least this long (s). Shorter hesitations are left alone.
    static let minimumStop = 10.0

    /// The activity with its stopped time removed. The original is returned unchanged
    /// when there is nothing to remove.
    ///
    /// Removing it everywhere closes the gaps, so later samples move earlier.
    /// Distances are never changed, which keeps user-defined laps where they were.
    static func trim(_ source: Activity, _ mode: TrimMode) -> Activity {
        let samples = source.samples
        guard mode != .none, samples.count > 1 else { return source }

        // Moving time that survives between each sample and the one before it.
        let standing = standingIntervals(source)
        let kept = samples.indices.map { i in
            i == 0 || standing[i] ? 0 : max(0, samples[i].moving - samples[i - 1].moving)
        }
        guard let last = kept.lastIndex(where: { $0 > 0 }), let firstMoving = kept.firstIndex(where: { $0 > 0 })
        else { return source }
        let first = mode == .all ? firstMoving - 1 : 0

        let oldElapsed = samples.map(\.elapsed), oldMoving = samples.map(\.moving)
        let newElapsed: [TimeInterval], newMoving: [TimeInterval]
        if mode == .all {
            var total = 0.0
            newElapsed = kept.map { total += $0; return total }
            newMoving = newElapsed
        } else {
            newElapsed = oldElapsed.map { min($0, oldElapsed[last]) }
            newMoving = oldMoving.map { min($0, oldMoving[last]) }
        }

        // The recording can run on after its last sample, e.g. paused and saved later.
        let sampledEnd = oldElapsed[oldElapsed.count - 1]
        let oldTotal = max(source.elapsedTime ?? 0, sampledEnd)
        let newTotal = mode == .all ? newElapsed[last]
            : (source.elapsedTime ?? sampledEnd) - (oldTotal - oldElapsed[last])
        guard newTotal > 0, (source.elapsedTime ?? sampledEnd) - newTotal >= 1 else { return source }

        var result = source
        let start = samples[first].time
        result.samples = (first...last).compactMap { i in
            guard mode == .end || i == first || kept[i] > 0 else { return nil }
            var sample = samples[i]
            sample.elapsed = newElapsed[i]
            sample.moving = newMoving[i]
            sample.time = start.addingTimeInterval(newElapsed[i])
            return sample
        }
        result.timeline = Timeline(original: oldElapsed, trimmed: newElapsed)
        if first > 0 { result.startTime = start }

        // Any distance recorded after the cut goes with it.
        func distance(upTo index: Int) -> Double { samples[...index].last { $0.distance != nil }?.distance ?? 0 }
        let lostDistance = max(0, distance(upTo: samples.count - 1) - distance(upTo: last))
        result.distance = source.distance.map { max(0, $0 - lostDistance) }
        result.elapsedTime = newTotal
        result.movingTime = mode == .all ? newTotal
            : source.movingTime.map { min($0 - (oldMoving[oldMoving.count - 1] - oldMoving[last]), newTotal) }
        if let distance = result.distance, let moving = result.movingTime, distance > 0, moving > 0 {
            result.avgSpeed = distance / moving
        }

        // Averages leave out the samples that were removed.
        if result.samples.count < samples.count {
            result.avgHeartRate = mean(result.samples, \.heartRate) ?? source.avgHeartRate
            result.avgCadence = mean(result.samples, \.cadence) ?? source.avgCadence
            result.avgPower = source.avgPower == nil ? nil : mean(result.samples, \.power) ?? source.avgPower
            result.maxHeartRate = result.samples.compactMap(\.heartRate).max() ?? source.maxHeartRate
            result.maxSpeed = result.samples.compactMap(\.speed).max() ?? source.maxSpeed
        }

        result.laps = trimLaps(source.laps, samples: result.samples, lostDistance: lostDistance, end: oldElapsed[last],
                               elapsed: { Timeline.interpolate($0, from: oldElapsed, to: newElapsed) },
                               oldMoving: { Timeline.interpolate($0, from: oldElapsed, to: oldMoving) },
                               newMoving: { Timeline.interpolate($0, from: oldElapsed, to: newMoving) },
                               closesGaps: mode == .all)
        return result
    }

    static func mean(_ samples: some Sequence<Sample>, _ key: (Sample) -> Double?) -> Double? {
        let values = samples.compactMap(key)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// For each sample, whether the time since the one before it was spent standing still.
    private static func standingIntervals(_ activity: Activity) -> [Bool] {
        let samples = activity.samples
        var standing = [Bool](repeating: false, count: samples.count)
        // Pool swims record distance once a length, so a slow length would look like a stop.
        if case .swimming = activity.sport { return standing }
        let located = samples.indices.filter { samples[$0].distance != nil }
        // Without any distance (e.g. weights) there is no telling whether someone moved.
        guard let last = located.last, let total = samples[last].distance, total > 0 else { return standing }

        func isSlow(_ a: Int, _ b: Int) -> Bool {
            (samples[b].distance ?? 0) - (samples[a].distance ?? 0) < speedLimit * (samples[b].moving - samples[a].moving)
        }

        // Judge whole stretches of `minimumStop`, since GPS drifts a little from second to second.
        var end = 0
        for start in located.indices {
            while end < located.count, samples[located[end]].moving - samples[located[start]].moving < minimumStop { end += 1 }
            guard end < located.count else { break }
            if isSlow(located[start], located[end]) {
                for i in located[start] + 1...located[end] { standing[i] = true }
            }
        }

        // A stretch can take in the last strides before a stop or the first after it. Give those back.
        func isMovingEdge(_ position: Int) -> Bool {
            let a = located[position - 1], b = located[position]
            return standing[b] && samples[b].moving > samples[a].moving && !isSlow(a, b)
        }
        func giveBack(_ position: Int) {
            for i in located[position - 1] + 1...located[position] { standing[i] = false }
        }
        guard located.count > 1 else { return standing }
        for p in 1..<located.count where !standing[located[p - 1]] && isMovingEdge(p) { giveBack(p) }
        for p in (1..<located.count).reversed() {
            let nextIsStanding = p + 1 < located.count && standing[located[p + 1]]
            if !nextIsStanding && isMovingEdge(p) { giveBack(p) }
        }

        // What's left may be too short to count after all.
        var from = 1
        while from < samples.count {
            guard standing[from] else { from += 1; continue }
            var to = from
            while to + 1 < samples.count, standing[to + 1] { to += 1 }
            if samples[to].moving - samples[from - 1].moving < minimumStop {
                for i in from...to { standing[i] = false }
            }
            from = to + 1
        }
        return standing
    }

    private static func trimLaps(
        _ laps: [Lap], samples: [Sample], lostDistance: Double, end: TimeInterval,
        elapsed: (TimeInterval) -> TimeInterval, oldMoving: (TimeInterval) -> TimeInterval,
        newMoving: (TimeInterval) -> TimeInterval, closesGaps: Bool
    ) -> [Lap] {
        var result: [Lap] = []
        for (index, original) in laps.enumerated() {
            var lap = original
            let from = original.start
            let to = original.elapsed.map { from + $0 }
                ?? (index + 1 < laps.count ? laps[index + 1].start : .infinity)
            let before = oldMoving(to) - oldMoving(from), after = newMoving(to) - newMoving(from)
            if after < 0.5, from >= end || before >= 0.5 { continue } // nothing left of it

            lap.id = result.count + 1
            lap.start = elapsed(from)
            lap.time = original.time.map { max(0, $0 - (before - after)) }
            lap.elapsed = closesGaps ? lap.time : (to > end ? elapsed(to) - lap.start : original.elapsed)
            if to > end, from < end { lap.distance = original.distance.map { max(0, $0 - lostDistance) } }
            if before - after > 0.5 {
                let window = samples.filter { $0.elapsed > lap.start && $0.elapsed <= elapsed(to) }
                lap.avgHeartRate = mean(window, \.heartRate) ?? original.avgHeartRate
                if original.avgPower != nil { lap.avgPower = mean(window, \.power) ?? original.avgPower }
            }
            if let d = lap.distance, let t = lap.time, d > 0, t > 0 { lap.avgSpeed = d / t }
            result.append(lap)
        }
        return result
    }
}

/// An open activity's trimming: what was chosen, the result, and what each choice removes.
struct ActivityEdit: Sendable {
    let mode: TrimMode
    let activity: Activity
    let removable: [TrimMode: TimeInterval]

    init(_ original: Activity, mode: TrimMode) {
        var removable: [TrimMode: TimeInterval] = [:]
        var chosen = original
        for option in [TrimMode.end, .all] {
            let trimmed = StoppedTime.trim(original, option)
            if trimmed.timeline != nil {
                removable[option] = (original.elapsedTime ?? original.samples.last?.elapsed ?? 0) - (trimmed.elapsedTime ?? 0)
            }
            if option == mode { chosen = trimmed }
        }
        self.mode = mode
        self.activity = chosen
        self.removable = removable
    }
}
