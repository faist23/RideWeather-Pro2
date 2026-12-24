import Foundation

// Regression: the AI quoted TSB +10.8 while the chart showed +2.4, because
// unsynced days were stored as rest days and the summary was not reloaded.

@MainActor func runChecks() -> Never {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: today)! }

    var failures = 0
    func check(_ ok: Bool, _ name: String) {
        if !ok { failures += 1 }
        fputs("\(ok ? "PASS" : "FAIL"): \(name)\n", stderr)
    }
    func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.05 } ?? false }

    let syncKey = "lastTrainingLoadSync"
    let storage = TrainingLoadStorage.shared
    let manager = TrainingLoadManager.shared

    /// Alternating easy and hard days, like the history that showed the bug.
    func seedRides(through lastOffset: Int) -> [DailyTrainingLoad] {
        (-120...lastOffset).map { DailyTrainingLoad(date: day($0), tss: $0 % 2 == 0 ? 3 : 55, rideCount: 1) }
    }

    // 1. Unsynced days are not invented, and zeros stored by older builds are removed.
    storage.loads = manager.recalculateMetrics(for: seedRides(through: -3)
        + (-2...0).map { DailyTrainingLoad(date: day($0), tss: 0) })
    let inflated = manager.getCurrentSummary()!.currentTSB
    UserDefaults.standard.set(day(-3).addingTimeInterval(20 * 3600), forKey: syncKey)
    manager.fillMissingDays()
    let known = manager.getCurrentSummary()!.currentTSB
    check(storage.loads.last?.date == day(-3), "unsynced days are not stored as rest days")
    check(inflated > known + 5, "fixture reproduces the inflated TSB")

    // 2. Unsynced days are drawn as projections, with no gap.
    let projected = manager.getProjectedLoads(for: 14)
    check(projected.first?.date == day(-2) && projected.last?.date == day(14), "projection starts after the last known day")

    // 3. New rides with unchanged readiness still update the summary the AI reads.
    let readiness = PhysiologicalReadiness(latestHRV: 50, averageHRV: 60, latestRHR: 55, averageRHR: 52, sleepDuration: 24_000)
    let viewModel = TrainingLoadViewModel()
    viewModel.refresh(readiness: readiness)
    check(near(viewModel.summary?.currentTSB, known), "summary starts at the last known TSB")
    manager.updateBatchLoads([
        day(-2): (tss: 3, rideCount: 1, distance: 0, duration: 0),
        day(-1): (tss: 52, rideCount: 2, distance: 0, duration: 0),
        day(0): (tss: 3, rideCount: 1, distance: 0, duration: 0),
    ])
    UserDefaults.standard.set(Date(), forKey: syncKey)
    manager.fillMissingDays()
    viewModel.refresh(readiness: readiness)
    viewModel.loadPeriod(.month, forceReload: true)
    let charted = viewModel.dailyLoads.last { !$0.isProjected }?.tsb
    check(charted != nil && near(viewModel.summary?.currentTSB, charted!), "AI summary matches the chart after a sync")
    check(!near(viewModel.summary?.currentTSB, known), "the sync changed TSB")

    // 4. Days a sync did check are still real rest days, as are gaps between rides.
    storage.loads = [DailyTrainingLoad(date: day(-6), tss: 50, rideCount: 1), DailyTrainingLoad(date: day(-3), tss: 50, rideCount: 1)]
    manager.fillMissingDays()
    check(storage.loads.count == 7 && storage.loads.last?.date == today, "checked rideless days are filled through today")

    // 5. With no service to check, manual entry still decays through today.
    storage.loads = [DailyTrainingLoad(date: day(-3), tss: 50, rideCount: 1)]
    UserDefaults.standard.set(day(-3), forKey: syncKey)
    DataSourceManager.shared.configuration.trainingLoadSource = .manual
    manager.fillMissingDays()
    check(storage.loads.last?.date == today, "manual entry fills through today")

    // 6. Each ride resolves to the FTP in effect that day.
    let ftp = FTPHistory.shared
    check(ftp.watts(on: today) == nil, "no history leaves the fallback FTP in use")
    ftp.recordCurrent(watts: 250)
    check(ftp.entries.isEmpty, "a new rider's first FTP change does not invent history")
    ftp.seedIfEmpty(watts: 201)
    ftp.recordCurrent(watts: 205)
    check(ftp.watts(on: day(-30)) == 201 && ftp.watts(on: today) == 205, "changing FTP today keeps the old FTP for past rides")
    ftp.recordCurrent(watts: 206)
    check(ftp.entries.count == 2 && ftp.watts(on: today) == 206, "a second change today replaces the first")
    ftp.save(date: day(-40), watts: 186)
    ftp.save(date: day(-20), watts: 194)
    check(ftp.watts(on: day(-60)) == 186, "rides before the history use its first entry")
    check(ftp.watts(on: day(-21).addingTimeInterval(20 * 3600)) == 186, "the evening before a change uses the old FTP")
    check(ftp.watts(on: day(-20)) == 194, "a change applies from its own day")
    let entry = ftp.entries.first { $0.watts == 194 }!
    ftp.save(date: day(-15), watts: 195, replacing: entry)
    check(ftp.watts(on: day(-18)) == 186 && ftp.watts(on: day(-15)) == 195, "editing moves the entry instead of duplicating it")
    ftp.delete(ftp.entries.first { $0.watts == 195 }!)
    check(ftp.watts(on: day(-15)) == 186 && ftp.needsRecalculation, "deleting falls back to the previous entry")
    // 7. Strava's value counts only when it changes.
    check(!ftp.recordStrava(watts: 183) && ftp.watts(on: today) == 206, "the first Strava read does not override the current FTP")
    check(!ftp.recordStrava(watts: 183) && ftp.watts(on: today) == 206, "an unchanged Strava FTP is ignored")
    check(ftp.recordStrava(watts: 210) && ftp.watts(on: today) == 210 && ftp.watts(on: day(-30)) == 186, "a changed Strava FTP applies from today only")
    check(!ftp.recordStrava(watts: 0) && ftp.watts(on: today) == 210, "an invalid Strava FTP is ignored")
    UserDefaults.standard.removeObject(forKey: "lastSeenStravaFTP")
    UserDefaults.standard.removeObject(forKey: "ftpHistoryNeedsRecalculation")

    fputs(failures == 0 ? "ALL PASS\n" : "\(failures) FAILED\n", stderr)
    UserDefaults.standard.removeObject(forKey: syncKey)
    exit(failures == 0 ? 0 : 1)
}

MainActor.assumeIsolated { runChecks() }
