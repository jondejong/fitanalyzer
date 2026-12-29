import Foundation

enum FitExportError: LocalizedError {
    case nothingToExport

    var errorDescription: String? { "This activity has no recorded track to export." }
}

/// Writes an activity, with its edits, as a new FIT file.
///
/// Recorded points opened from a file are copied byte for byte apart from their
/// time and distance, so measurements this app doesn't show survive. Timer events,
/// laps and totals are written afresh, because the edits change them.
enum FitEncoder {
    /// A lap to write, with times in seconds after the activity's first sample.
    struct ExportLap {
        var start: TimeInterval
        var end: TimeInterval
        var time: TimeInterval
        var distance: Double?
        var avgHeartRate: Double?
        var maxHeartRate: Double?
        var maxSpeed: Double?
        var avgPower: Double?
        var ascent: Double?
    }

    static let epoch: TimeInterval = 631_065_600 // 1989-12-31T00:00:00Z

    /// The user's own laps when there are any, otherwise the recorded ones.
    static func laps(for activity: Activity, splits: [Double]) -> [ExportLap] {
        if !splits.isEmpty {
            let custom = IntervalTrack(activity).laps(splits: splits)
            if !custom.isEmpty {
                return custom.map {
                    ExportLap(start: $0.startElapsed, end: $0.endElapsed, time: $0.time, distance: $0.distance,
                              avgHeartRate: $0.avgHeartRate, maxHeartRate: $0.maxHeartRate, maxSpeed: $0.maxSpeed)
                }
            }
        }
        if !activity.laps.isEmpty {
            return activity.laps.map { lap in
                let elapsed = max(lap.elapsed ?? 0, lap.time ?? 0)
                return ExportLap(start: lap.start, end: lap.start + elapsed, time: lap.time ?? elapsed,
                                 distance: lap.distance, avgHeartRate: lap.avgHeartRate, avgPower: lap.avgPower,
                                 ascent: lap.ascent)
            }
        }
        let elapsed = activity.elapsedTime ?? activity.samples.last?.elapsed ?? 0
        return [ExportLap(start: 0, end: elapsed, time: activity.movingTime ?? elapsed, distance: activity.distance,
                          avgHeartRate: activity.avgHeartRate, maxHeartRate: activity.maxHeartRate,
                          maxSpeed: activity.maxSpeed, avgPower: activity.avgPower, ascent: activity.ascent)]
    }

    static func encode(_ activity: Activity, splits: [Double] = []) throws -> Data {
        guard let first = activity.samples.first, let last = activity.samples.last else {
            throw FitExportError.nothingToExport
        }
        let cadenceScale: Double = activity.sport.isFootSport ? 2 : 1
        let started = activity.startTime ?? first.time
        let finished = max(started.addingTimeInterval(activity.elapsedTime ?? last.elapsed), last.time)
        func stamp(_ date: Date) -> Double { (date.timeIntervalSince1970 - epoch).rounded() }
        func stamp(_ elapsed: TimeInterval) -> Double { stamp(first.time.addingTimeInterval(elapsed)) }

        var out = Writer()
        let source = activity.fitData.map { [UInt8]($0) } ?? []
        let messages = try activity.fitData.map(FitDecoder.decode) ?? []

        // MARK: What the file is and what recorded it
        if let raw = messages.first(where: { $0.globalNumber == 0 })?.raw {
            out.copy(raw, from: source)
        } else {
            out.write(0, [
                (0, .enumeration, 4),         // an activity
                (1, .uint16, 255),            // manufacturer: none assigned
                (4, .uint32, stamp(started)),
            ])
        }

        // MARK: Recorded points, with timer events around the pauses
        func timer(_ time: Double, type: Double) {
            out.write(21, [(253, .uint32, time), (0, .enumeration, 0), (1, .enumeration, type)])
        }
        var isStopped = false
        func writeTimerEvents(before index: Int) {
            guard index > 0 else { return timer(stamp(first.time), type: 0) }
            let a = activity.samples[index - 1], b = activity.samples[index]
            let moved = max(0, b.moving - a.moving)
            if b.elapsed - a.elapsed - moved > 0.5 {
                if isStopped, moved > 0 {
                    timer(stamp(a.elapsed), type: 0)
                    isStopped = false
                }
                if !isStopped { timer(stamp(a.elapsed + moved), type: 4) }
                isStopped = true
            } else if isStopped {
                timer(stamp(a.elapsed), type: 0)
                isStopped = false
            }
        }

        if messages.isEmpty {
            for (index, sample) in activity.samples.enumerated() {
                writeTimerEvents(before: index)
                out.write(20, [
                    (253, .uint32, stamp(sample.elapsed)),
                    (0, .sint32, sample.latitude.map(semicircles)),
                    (1, .sint32, sample.longitude.map(semicircles)),
                    (2, .uint16, sample.altitude.map { ($0 + 500) * 5 }),
                    (3, .uint8, sample.heartRate),
                    (4, .uint8, sample.cadence.map { $0 / cadenceScale }),
                    (5, .uint32, sample.distance.map { $0 * 100 }),
                    (6, .uint16, sample.speed.map { $0 * 1000 }),
                    (7, .uint16, sample.power),
                ])
            }
        } else {
            var record = 0, next = 0
            for message in messages {
                guard let raw = message.raw else { continue }
                switch message.globalNumber {
                case 20:
                    // Samples are numbered in the order the file's timestamped records come.
                    guard message.number(253) != nil else { continue }
                    defer { record += 1 }
                    guard next < activity.samples.count, activity.samples[next].id == record else { continue }
                    writeTimerEvents(before: next)
                    let sample = activity.samples[next]
                    var changes: [UInt8: Double] = [253: stamp(sample.elapsed)]
                    if let distance = sample.distance { changes[5] = distance * 100 }
                    out.copy(raw, from: source, changing: changes)
                    next += 1
                case 49 where message.recording > 0, 3 where message.recording > 0:
                    continue
                case 49, 3, 206, 207: // creator, user, developer field descriptions
                    out.copy(raw, from: source)
                case 23: // devices and sensors
                    let time = message.number(253).map { min(max($0, stamp(started)), stamp(finished)) }
                    out.copy(raw, from: source, changing: time.map { [253: $0] } ?? [:])
                case 101: // pool lengths
                    guard let from = message.number(2), let to = message.number(253),
                          let original = originalStart(of: messages) else { continue }
                    let map = { (time: Double) in activity.timeline?.map(time - original) ?? time - original }
                    let start = stamp(map(from)), end = stamp(map(to))
                    guard end > start else { continue }
                    var changes: [UInt8: Double] = [2: start, 253: end]
                    if end - start < to - from {
                        changes[3] = (end - start) * 1000
                        changes[4] = min(message.number(4) ?? .infinity, (end - start) * 1000)
                    }
                    out.copy(raw, from: source, changing: changes)
                default:
                    // Anything else describes the recording as it was before the edits.
                    continue
                }
            }
        }
        timer(stamp(finished), type: 4)

        // MARK: Laps and totals
        let laps = laps(for: activity, splits: splits)
        for (index, lap) in laps.enumerated() {
            let window = activity.samples.filter {
                ($0.elapsed > lap.start || index == 0) && $0.elapsed <= lap.end
            }
            func mean(_ key: (Sample) -> Double?) -> Double? { StoppedTime.mean(window, key) }
            let from = window.first { $0.latitude != nil }, to = window.last { $0.latitude != nil }
            out.write(19, [
                (254, .uint16, Double(index)),
                (253, .uint32, stamp(lap.end)),
                (0, .enumeration, 9), (1, .enumeration, 1), // lap, stop
                (2, .uint32, stamp(lap.start)),
                (3, .sint32, from?.latitude.map(semicircles)), (4, .sint32, from?.longitude.map(semicircles)),
                (5, .sint32, to?.latitude.map(semicircles)), (6, .sint32, to?.longitude.map(semicircles)),
                (7, .uint32, max(lap.end - lap.start, lap.time) * 1000),
                (8, .uint32, lap.time * 1000),
                (9, .uint32, lap.distance.map { $0 * 100 }),
                (13, .uint16, lap.distance.flatMap { lap.time > 0 ? $0 / lap.time * 1000 : nil }),
                (14, .uint16, (lap.maxSpeed ?? window.compactMap(\.speed).max()).map { $0 * 1000 }),
                (15, .uint8, lap.avgHeartRate ?? mean(\.heartRate)),
                (16, .uint8, lap.maxHeartRate ?? window.compactMap(\.heartRate).max()),
                (17, .uint8, mean(\.cadence).map { $0 / cadenceScale }),
                (19, .uint16, lap.avgPower ?? mean(\.power)),
                (21, .uint16, lap.ascent),
                (24, .enumeration, 0), // ended by hand
                (25, .enumeration, activity.sportCode.map(Double.init)),
            ])
        }
        let elapsed = finished.timeIntervalSince(started)
        let moving = min(activity.movingTime ?? elapsed, elapsed)
        out.write(18, [
            (254, .uint16, 0),
            (253, .uint32, stamp(finished)),
            (0, .enumeration, 8), (1, .enumeration, 1), // session, stop
            (2, .uint32, stamp(started)),
            (3, .sint32, first.latitude.map(semicircles)), (4, .sint32, first.longitude.map(semicircles)),
            (5, .enumeration, Double(activity.sportCode ?? 0)),
            (6, .enumeration, Double(activity.subSportCode ?? 0)),
            (7, .uint32, elapsed * 1000),
            (8, .uint32, moving * 1000),
            (9, .uint32, activity.distance.map { $0 * 100 }),
            (11, .uint16, activity.calories),
            (14, .uint16, activity.avgSpeed.map { $0 * 1000 }),
            (15, .uint16, activity.maxSpeed.map { $0 * 1000 }),
            (16, .uint8, activity.avgHeartRate),
            (17, .uint8, activity.maxHeartRate),
            (18, .uint8, activity.avgCadence.map { $0 / cadenceScale }),
            (19, .uint8, activity.maxCadence.map { $0 / cadenceScale }),
            (20, .uint16, activity.avgPower),
            (21, .uint16, activity.maxPower),
            (22, .uint16, activity.ascent),
            (23, .uint16, activity.descent),
            (25, .uint16, 0),
            (26, .uint16, Double(laps.count)),
            (28, .enumeration, 0), // ended with the activity
        ])
        // Local time, worked out from the zone the original was recorded in.
        let zone = messages.first { $0.globalNumber == 34 }.flatMap { message in
            message.number(5).flatMap { local in message.number(253).map { local - $0 } }
        }
        out.write(34, [
            (253, .uint32, stamp(finished)),
            (0, .uint32, moving * 1000),
            (1, .uint16, 1),
            (2, .enumeration, 0),
            (3, .enumeration, 26), (4, .enumeration, 1), // activity, stop
            (5, .uint32, zone.map { stamp(finished) + $0 }),
        ])
        return out.file()
    }

    private static func semicircles(_ degrees: Double) -> Double { degrees * 2_147_483_648 / 180 }

    /// Timestamp of the first recorded point, which elapsed times count from.
    private static func originalStart(of messages: [FitMessage]) -> Double? {
        messages.first { $0.globalNumber == 20 && $0.number(253) != nil }?.number(253)
    }

    // MARK: Binary format

    private enum BaseType: UInt8 {
        case enumeration = 0x00, uint8 = 0x02, uint16 = 0x84, sint32 = 0x85, uint32 = 0x86

        var size: Int {
            switch self {
            case .enumeration, .uint8: return 1
            case .uint16: return 2
            case .sint32, .uint32: return 4
            }
        }

        /// The value as an integer; missing or out of range becomes FIT's "invalid" marker.
        func integer(_ value: Double?) -> UInt32 {
            let invalid: UInt32
            let range: ClosedRange<Double>
            switch self {
            case .enumeration, .uint8: (invalid, range) = (0xFF, 0...254)
            case .uint16: (invalid, range) = (0xFFFF, 0...65_534)
            case .uint32: (invalid, range) = (0xFFFF_FFFF, 0...4_294_967_294)
            case .sint32: (invalid, range) = (0x7FFF_FFFF, -2_147_483_648...2_147_483_646)
            }
            guard let value = value?.rounded(), range.contains(value) else { return invalid }
            return self == .sint32 ? UInt32(bitPattern: Int32(value)) : UInt32(value)
        }
    }

    private static func bytes(_ value: UInt32, size: Int, bigEndian: Bool = false) -> [UInt8] {
        let little = (0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
        return bigEndian ? little.reversed() : little
    }

    private struct Writer {
        private var body: [UInt8] = []
        /// The layouts currently assigned to FIT's 16 local message numbers.
        private var layouts = [[UInt8]?](repeating: nil, count: 16)
        private var nextSlot = 0

        /// Writes a message of our own.
        mutating func write(_ global: UInt16, _ fields: [(number: UInt8, type: BaseType, value: Double?)]) {
            let layout = FitLayout(globalNumber: global, bigEndian: false, fields: fields.map {
                .init(number: $0.number, size: $0.type.size, baseType: $0.type.rawValue)
            })
            append(layout, fields.flatMap { FitEncoder.bytes($0.type.integer($0.value), size: $0.type.size) })
        }

        /// Copies a message from another file, replacing the given four-byte fields.
        mutating func copy(_ raw: FitRawMessage, from source: [UInt8], changing changes: [UInt8: Double] = [:]) {
            var layout = raw.layout
            var data = Array(source[raw.range])
            if raw.compressedTimestamp {
                // Its time was in the header, relative to the message before. Give it a field instead.
                layout = FitLayout(globalNumber: layout.globalNumber, bigEndian: layout.bigEndian,
                                   fields: [.init(number: 253, size: 4, baseType: BaseType.uint32.rawValue)] + layout.fields,
                                   developerFields: layout.developerFields)
                data = [0, 0, 0, 0] + data
            }
            var offset = 0
            for field in layout.fields {
                if let value = changes[field.number], field.size == 4 {
                    data.replaceSubrange(offset..<offset + 4, with: FitEncoder.bytes(
                        BaseType.uint32.integer(value), size: 4, bigEndian: layout.bigEndian))
                }
                offset += field.size
            }
            append(layout, data)
        }

        private mutating func append(_ layout: FitLayout, _ data: [UInt8]) {
            var definition: [UInt8] = [0, layout.bigEndian ? 1 : 0]
            definition += FitEncoder.bytes(UInt32(layout.globalNumber), size: 2, bigEndian: layout.bigEndian)
            definition.append(UInt8(layout.fields.count))
            for field in layout.fields { definition += [field.number, UInt8(field.size), field.baseType] }
            let hasDeveloperFields = !layout.developerFields.isEmpty
            if hasDeveloperFields {
                definition.append(UInt8(layout.developerFields.count / 3))
                definition += layout.developerFields
            }

            let slot: Int
            if let known = layouts.firstIndex(of: definition) {
                slot = known
            } else {
                slot = nextSlot
                nextSlot = (nextSlot + 1) % layouts.count
                layouts[slot] = definition
                body.append((hasDeveloperFields ? 0x60 : 0x40) | UInt8(slot))
                body += definition
            }
            body.append(UInt8(slot))
            body += data
        }

        func file() -> Data {
            var result: [UInt8] = [14, 0x20] // header size, protocol 2.0
            result += FitEncoder.bytes(2132, size: 2) // profile version
            result += FitEncoder.bytes(UInt32(body.count), size: 4)
            result += Array(".FIT".utf8)
            result += FitEncoder.bytes(UInt32(FitEncoder.checksum(result)), size: 2)
            result += body
            result += FitEncoder.bytes(UInt32(FitEncoder.checksum(result)), size: 2)
            return Data(result)
        }
    }

    /// The CRC-16 used by FIT files.
    static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xA001 : crc >> 1 }
        }
        return crc
    }
}
