import Foundation

/// User-defined laps, kept between launches in the app's preferences.
///
/// Laps are stored as split distances in metres (see `IntervalTrack`), separately
/// for each activity file and unit system: laps made in miles aren't useful round
/// numbers in kilometres, so each unit system has its own set.
struct SavedLaps {
    private static let defaultsKey = "savedLaps"

    private let defaults: UserDefaults
    private var splits: [String: [Double]]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        splits = defaults.dictionary(forKey: Self.defaultsKey) as? [String: [Double]] ?? [:]
    }

    /// The splits for a file, identified by `Activity.fileID`. Empty when it has no
    /// laps of its own; setting an empty array deletes the saved entry.
    subscript(fileID: String, units: UnitSystem) -> [Double] {
        get { splits["\(fileID).\(units.rawValue)"] ?? [] }
        set {
            splits["\(fileID).\(units.rawValue)"] = newValue.isEmpty ? nil : newValue
            defaults.set(splits, forKey: Self.defaultsKey)
        }
    }
}

/// Which stopped time was removed from each activity, kept between launches like its laps.
struct SavedTrims {
    private static let defaultsKey = "savedTrims"

    private let defaults: UserDefaults
    private var modes: [String: String]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        modes = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
    }

    subscript(fileID: String) -> TrimMode {
        get { modes[fileID].flatMap(TrimMode.init) ?? .none }
        set {
            modes[fileID] = newValue == .none ? nil : newValue.rawValue
            defaults.set(modes, forKey: Self.defaultsKey)
        }
    }
}
