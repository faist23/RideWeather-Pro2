// Stand-ins for app singletons, so the real TrainingLoadManager and
// TrainingLoadViewModel compile and run on the Mac. Storage is in memory.
import Foundation
import Combine

final class TrainingLoadStorage {
    static let shared = TrainingLoadStorage()
    var loads: [DailyTrainingLoad] = []
    func loadAllDailyLoads() -> [DailyTrainingLoad] { loads }
    func saveDailyLoads(_ loads: [DailyTrainingLoad]) { self.loads = loads }
    func clearAll() { loads = [] }
    func getStorageSizeFormatted() -> String { "" }
}

struct RideAnalysis {
    var date: Date
    var trainingStressScore: Double
    var distance: Double
    var duration: TimeInterval
}

final class PhoneSessionManager {
    static let shared = PhoneSessionManager()
    func sendUpdate() {}
    func updateTrainingLoad(_ summary: TrainingLoadSummary) {}
}

struct DailyWellnessMetrics {
    var date: Date
    var totalSleep: TimeInterval?
    var restingHeartRate: Int?
}

struct WellnessSummary {
    var sleepDebt: Double?
    var averageSleepHours: Double?
}

final class WellnessManager {
    static let shared = WellnessManager()
    var currentSummary: WellnessSummary?
    var dailyMetrics: [DailyWellnessMetrics] = []
}

struct DataSourceConfiguration {
    enum TrainingLoadSource { case strava, appleHealth, garmin, manual }
    enum WellnessSource { case appleHealth, garmin, none }
    var trainingLoadSource = TrainingLoadSource.strava
    var wellnessSource = WellnessSource.appleHealth
}

final class DataSourceManager {
    static let shared = DataSourceManager()
    var configuration = DataSourceConfiguration()
}

/// In-memory; the real one writes to Documents.
final class JSONFileStorage<Element: Codable> {
    private var items: [Element] = []
    init(fileName: String, legacyUserDefaultsKey: String, label: String) {}
    func load() -> [Element] { items }
    func save(_ items: [Element]) { self.items = items }
}
