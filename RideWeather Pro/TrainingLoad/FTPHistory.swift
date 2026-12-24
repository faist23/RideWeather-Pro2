//
//  FTPHistory.swift
//  RideWeather Pro
//
//  Dated FTP values, so each ride is scored with the FTP in effect that day.
//

import Foundation
import Observation

struct FTPEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Start of the first day this FTP applies.
    var date: Date
    var watts: Int
}

/// The rider's FTP over time. `AppSettings.functionalThresholdPower` stays the
/// current value; it always equals the entry in effect today.
@Observable
final class FTPHistory {
    static let shared = FTPHistory()
    static let validWatts = 100...450

    /// Oldest first, at most one per day.
    private(set) var entries: [FTPEntry]

    /// True after an edit until training load is recalculated.
    var needsRecalculation: Bool {
        didSet { UserDefaults.standard.set(needsRecalculation, forKey: Self.recalculationKey) }
    }

    private static let stravaKey = "lastSeenStravaFTP"
    private static let recalculationKey = "ftpHistoryNeedsRecalculation"
    private let storage = JSONFileStorage<FTPEntry>(
        fileName: "ftpHistory.json",
        legacyUserDefaultsKey: "ftpHistory",
        label: "FTP History"
    )

    private init() {
        entries = storage.load().sorted { $0.date < $1.date }
        needsRecalculation = UserDefaults.standard.bool(forKey: Self.recalculationKey)
    }

    /// FTP in effect on `date`. Rides older than the first entry use the first
    /// entry, the closest known value. Nil when there is no history.
    func watts(on date: Date) -> Double? {
        (entries.last { $0.date <= date } ?? entries.first).map { Double($0.watts) }
    }

    /// Starts the history with the FTP that existing rides were scored with.
    /// Dated yesterday so a change made today does not overwrite it.
    func seedIfEmpty(watts: Int) {
        guard entries.isEmpty, watts > 0 else { return }
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        upsert(date: yesterday, watts: watts)
    }

    /// Records a change made in Settings, effective today.
    func recordCurrent(watts: Int) {
        guard !entries.isEmpty, self.watts(on: Date()) != Double(watts) else { return }
        upsert(date: Date(), watts: watts)
    }

    /// Records the FTP read from the Strava profile, effective today. Strava gives only
    /// the current value, so it counts only when it changed since the last read: an old
    /// profile value must not override a newer one entered here.
    /// - Returns: true when `watts` is a new FTP the app should start using.
    func recordStrava(watts: Int) -> Bool {
        guard Self.validWatts.contains(watts) else { return false }
        let lastSeen = UserDefaults.standard.integer(forKey: Self.stravaKey)
        UserDefaults.standard.set(watts, forKey: Self.stravaKey)
        guard lastSeen != 0, lastSeen != watts else { return false }
        recordCurrent(watts: watts)
        return true
    }

    /// Adds an entry, or moves/changes `existing`. Replaces any entry on the same day.
    func save(date: Date, watts: Int, replacing existing: FTPEntry? = nil) {
        entries.removeAll { $0.id == existing?.id }
        upsert(date: date, watts: watts)
        needsRecalculation = true
    }

    func delete(_ entry: FTPEntry) {
        entries.removeAll { $0.id == entry.id }
        storage.save(entries)
        needsRecalculation = true
    }

    private func upsert(date: Date, watts: Int) {
        let calendar = Calendar.current
        entries.removeAll { calendar.isDate($0.date, inSameDayAs: date) }
        entries.append(FTPEntry(date: calendar.startOfDay(for: date), watts: watts))
        entries.sort { $0.date < $1.date }
        storage.save(entries)
    }
}
