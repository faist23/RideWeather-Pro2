//
//  FTPHistoryView.swift
//  RideWeather Pro
//
//  Add, edit and delete dated FTP values, then rescore past rides with them.
//

import SwiftUI

struct FTPHistoryView: View {
    @EnvironmentObject private var viewModel: WeatherViewModel
    @EnvironmentObject private var stravaService: StravaService
    @EnvironmentObject private var garminService: GarminService
    @EnvironmentObject private var healthManager: HealthKitManager

    private let history = FTPHistory.shared
    @StateObject private var trainingSync = UnifiedTrainingLoadSync()
    @State private var editor: Editor?
    @State private var resultMessage: String?

    private enum Editor: Identifiable {
        case new
        case edit(FTPEntry)

        var id: String {
            switch self {
            case .new: "new"
            case .edit(let entry): entry.id.uuidString
            }
        }

        var entry: FTPEntry? {
            if case .edit(let entry) = self { entry } else { nil }
        }
    }

    /// Manual entry has no service to reload rides from.
    private var canReload: Bool {
        DataSourceManager.shared.configuration.trainingLoadSource != .manual
    }

    var body: some View {
        List {
            Section {
                ForEach(history.entries.reversed()) { entry in
                    Button {
                        editor = .edit(entry)
                    } label: {
                        LabeledContent("\(entry.watts) watts") {
                            Text(entry.date, format: .dateTime.year().month().day())
                        }
                    }
                    .foregroundStyle(.primary)
                    .swipeActions {
                        // The last entry stays: with none, past rides would have no FTP.
                        if history.entries.count > 1 {
                            Button("Delete", role: .destructive) {
                                history.delete(entry)
                                updateCurrentFTP()
                            }
                        }
                    }
                }
            } footer: {
                Text("Each FTP applies from its date until the next one. Older rides use the first entry.")
            }

            Section {
                Button {
                    Task { await recalculate() }
                } label: {
                    HStack {
                        Text("Recalculate Training Load")
                        if trainingSync.isSyncing {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(trainingSync.isSyncing || history.entries.isEmpty || !canReload)
            } footer: {
                if trainingSync.isSyncing {
                    Text(trainingSync.syncStatus)
                } else if !canReload {
                    Text("Connect a training source to rescore past rides.")
                } else if let resultMessage {
                    Text(resultMessage)
                } else if history.needsRecalculation {
                    Text("Your FTP history changed. Recalculate to rescore past rides.")
                } else {
                    Text("Reloads all your rides and scores each one with its FTP on that date.")
                }
            }
        }
        .navigationTitle("FTP History")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Add FTP", systemImage: "plus") { editor = .new }
        }
        .sheet(item: $editor) { editor in
            FTPEntryEditor(existing: editor.entry) { date, watts in
                history.save(date: date, watts: watts, replacing: editor.entry)
                resultMessage = nil
                updateCurrentFTP()
            }
        }
        .onAppear {
            history.seedIfEmpty(watts: viewModel.settings.functionalThresholdPower)
        }
    }

    /// Keeps the Settings value equal to the entry in effect today.
    private func updateCurrentFTP() {
        guard let watts = history.watts(on: Date()).map({ Int($0) }),
              watts != viewModel.settings.functionalThresholdPower else { return }
        viewModel.settings.functionalThresholdPower = watts
    }

    private func recalculate() async {
        resultMessage = nil
        let firstDay = TrainingLoadManager.shared.loadAllDailyLoads().map(\.date).min()
        await trainingSync.syncFromConfiguredSource(
            stravaService: stravaService,
            garminService: garminService,
            healthManager: healthManager,
            userFTP: Double(viewModel.settings.functionalThresholdPower),
            userLTHR: nil,
            startDate: firstDay
        )
        resultMessage = trainingSync.syncStatus
        // needsSync clears only when the sync succeeded.
        guard !trainingSync.needsSync else { return }
        history.needsRecalculation = false
        NotificationCenter.default.post(name: .trainingLoadRecalculated, object: nil)
    }
}

private struct FTPEntryEditor: View {
    let existing: FTPEntry?
    let onSave: (Date, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var date: Date
    @State private var wattsText: String

    init(existing: FTPEntry?, onSave: @escaping (Date, Int) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _date = State(initialValue: existing?.date ?? Date())
        _wattsText = State(initialValue: existing.map { "\($0.watts)" } ?? "")
    }

    private var watts: Int? {
        Int(wattsText).flatMap { FTPHistory.validWatts.contains($0) ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("FTP (watts)") {
                        TextField("Watts", text: $wattsText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    DatePicker("Effective from", selection: $date, in: ...Date(), displayedComponents: .date)
                } footer: {
                    if !wattsText.isEmpty && watts == nil {
                        Text("Enter \(FTPHistory.validWatts.lowerBound) to \(FTPHistory.validWatts.upperBound) watts.")
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add FTP" : "Edit FTP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let watts { onSave(date, watts) }
                        dismiss()
                    }
                    .disabled(watts == nil)
                }
            }
        }
    }
}

extension Notification.Name {
    static let trainingLoadRecalculated = Notification.Name("trainingLoadRecalculated")
}

#Preview {
    NavigationStack { FTPHistoryView() }
        .environmentObject(WeatherViewModel())
        .environmentObject(StravaService())
        .environmentObject(GarminService())
        .environmentObject(HealthKitManager())
}
