import SwiftUI
import SwiftData

struct MesoRolloverGuardSheet: View {
    @Environment(\.modelContext) private var context
    @Binding var isPresented: Bool
    @Binding var rescheduleDate: Date

    var body: some View {
        NavigationStack {
            Form {
                Section("Next mesocycle is due") {
                    if let scheduled = MesoLifecycle.scheduledStartDate {
                        Text("Scheduled start: \(scheduled.formatted(date: .long, time: .omitted))")
                            .font(.subheadline)
                    } else {
                        Text("Scheduled start: (missing)")
                            .font(.subheadline)
                    }

                    Text("Start now to reset W/D labeling and begin new block metrics. If life happened, delay or choose a new start date.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        let startDate = Date()
                        MesoRolloverActions.startToday(startDate, in: context)
                        isPresented = false
                        Haptics.success()
                    } label: {
                        Text("Start Today (W1D1)")
                    }
                }

                Section("Delay") {
                    Button {
                        MesoRolloverActions.delay(byDays: 1, in: context)
                        isPresented = false
                    } label: {
                        Text("Delay 1 day")
                    }

                    Button {
                        MesoRolloverActions.delay(byDays: 7, in: context)
                        isPresented = false
                    } label: {
                        Text("Delay 1 week")
                    }
                }

                Section("Choose a new start date") {
                    DatePicker("New start date", selection: $rescheduleDate, displayedComponents: [.date])

                    Button {
                        MesoRolloverActions.reschedule(to: rescheduleDate, in: context)
                        isPresented = false
                    } label: {
                        Text("Reschedule")
                    }
                }

                Section {
                    Button {
                        MesoRolloverActions.snoozeUntilTomorrow(in: context)
                        isPresented = false
                    } label: {
                        Text("Not now (remind me tomorrow)")
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Start New Mesocycle?")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        // keep it due; will prompt again next time unless snoozed
                        isPresented = false
                    }
                }
            }
        }
    }
}
