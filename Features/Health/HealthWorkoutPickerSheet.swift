import SwiftUI
import HealthKit

struct HealthWorkoutPickerSheet: View {
    let title: String
    let choices: [HealthKitWorkoutSummarySyncService.WorkoutChoice]
    let onSelect: (HealthKitWorkoutSummarySyncService.WorkoutChoice) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if choices.isEmpty {
                    Text("No workouts on these days. If you expect one, check that this app may read Workouts in Settings, Health.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(choices) { choice in
                    Button {
                        onSelect(choice)
                    } label: {
                        row(choice)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                }
            }
        }
    }

    private func row(_ choice: HealthKitWorkoutSummarySyncService.WorkoutChoice) -> some View {
        let workout = choice.workout
        return VStack(alignment: .leading, spacing: 4) {
            Text(activityName(workout.workoutActivityType))
                .font(.headline)

            Text("\(workout.startDate.formatted(date: .abbreviated, time: .shortened)) to \(workout.endDate.formatted(date: .omitted, time: .shortened)) • \(formatDuration(workout.duration))")
                .font(.caption)
                .foregroundStyle(.secondary)

            if choice.isCurrent {
                Text("Linked to this session").font(.caption2.bold())
            } else if let other = choice.linkedElsewhere {
                Text("Linked to \(WorkoutSessionName.text(other))").font(.caption2.bold())
            } else if choice.overlaps {
                Text("During this session").font(.caption2.bold())
            }

            Text("Source: \(workout.sourceRevision.source.name)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func activityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .traditionalStrengthTraining:
            return "Strength Training"
        case .functionalStrengthTraining:
            return "Functional Strength"
        case .highIntensityIntervalTraining:
            return "HIIT"
        case .running:
            return "Running"
        case .walking:
            return "Walking"
        case .cycling:
            return "Cycling"
        default:
            return "Workout"
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let m = total / 60
        let s = total % 60
        return "\(m):" + String(format: "%02d", s)
    }
}
