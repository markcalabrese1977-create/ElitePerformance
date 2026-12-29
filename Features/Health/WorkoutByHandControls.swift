import SwiftUI
import SwiftData
import HealthKit

/// History detail: change or remove a session's workout by hand.
struct WorkoutByHandControls: View {
    @Environment(\.modelContext) private var context
    let session: Session

    private struct Choices: Identifiable {
        let id = UUID()
        let list: [HealthKitWorkoutSummarySyncService.WorkoutChoice]
    }

    @State private var choices: Choices?
    @State private var move: (workout: HKWorkout, holder: String)?
    @State private var failure: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                run { choices = Choices(list: try await HealthKitWorkoutSummarySyncService.workoutChoices(for: session, in: context)) }
            } label: {
                Label("Change workout", systemImage: "arrow.triangle.2.circlepath")
            }
            if session.hkWorkoutUUID != nil {
                Button(role: .destructive) {
                    run { try HealthKitWorkoutSummarySyncService.removeWorkout(from: session, in: context) }
                } label: {
                    Label("Remove workout", systemImage: "minus.circle")
                }
            }
        }
        .buttonStyle(.bordered)
        .disabled(busy)
        .sheet(item: $choices) { shown in
            HealthWorkoutPickerSheet(title: "Change workout", choices: shown.list) { choice in
                choices = nil
                link(choice.workout, moving: false)
            } onCancel: {
                choices = nil
            }
        }
        .alert("Move this workout?", isPresented: Binding(get: { move != nil }, set: { if !$0 { move = nil } }), presenting: move) { pending in
            Button("Move it here") { link(pending.workout, moving: true) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("It is linked to \(pending.holder). That session will be left without a workout.")
        }
        .alert("The workout was not changed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func link(_ workout: HKWorkout, moving: Bool) {
        run {
            switch try await HealthKitWorkoutSummarySyncService.link(workout, to: session, in: context, moving: moving) {
            case .linked:
                HealthKitWorkoutSummarySyncService.scheduleReread(of: session, in: context)
            case .heldBy(let other):
                move = (workout, WorkoutSessionName.text(other))
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            do { try await action() } catch { failure = error.localizedDescription }
            busy = false
        }
    }
}

/// How a session is named when it holds a workout: its label and the day it was done.
enum WorkoutSessionName {
    static func text(_ session: Session) -> String {
        let label = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let day = (session.completedAt ?? session.date).formatted(.dateTime.month().day())
        return "\(label.isEmpty ? "Workout" : label), \(day)"
    }
}
