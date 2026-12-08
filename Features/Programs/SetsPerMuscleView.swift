// Features/Programs/SetsPerMuscleView.swift
import SwiftUI
import SwiftData

/// Weekly planned sets per muscle of a block, week by week: direct sets, and sets weighted by the graded table (a bench press also
/// credits triceps and front delts by their share). Advisory only; nothing here changes a plan.
struct SetsPerMuscleView: View {
    let block: MesoBlock
    @Query private var customs: [CustomExercise]
    @State private var selected: Int?

    private var weeks: [BlockSetsPerMuscle.Week] { BlockSetsPerMuscle.weeks(of: block, customs: customs) }

    var body: some View {
        let weeks = weeks
        let current = weeks.first { $0.index == (selected ?? weeks.first?.index) } ?? weeks.first
        List {
            if weeks.isEmpty {
                Text("No sessions in this block yet.").foregroundStyle(.secondary)
            } else {
                Section {
                    Picker("Week", selection: Binding(get: { selected ?? weeks.first?.index ?? 1 }, set: { selected = $0 })) {
                        ForEach(weeks) { w in Text("Week \(w.index)\(w.isDeload ? " (deload)" : "")").tag(w.index) }
                    }
                }
                if let current {
                    Section {
                        HStack {
                            Text("Muscle").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text("Direct").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                            Text("Weighted").font(.caption).foregroundStyle(.secondary).frame(width: 72, alignment: .trailing)
                        }
                        ForEach(BlockSetsPerMuscle.rows(current)) { r in
                            HStack {
                                Text(r.name)
                                Spacer()
                                Text(r.direct.formatted(.number.precision(.fractionLength(0...1)))).frame(width: 64, alignment: .trailing)
                                Text(r.weighted.formatted(.number.precision(.fractionLength(0...2)))).foregroundStyle(.secondary).frame(width: 72, alignment: .trailing)
                            }
                        }
                    } footer: {
                        Text("Direct: sets of exercises that train the muscle as the main mover. Weighted: direct sets plus each helper muscle's share (0.25 or 0.5).")
                    }
                    if current.unmappedSets > 0 {
                        Section {
                            ForEach(current.unmapped.keys.sorted(), id: \.self) { id in
                                HStack { Text(ExerciseCatalog.displayName(for: id)); Spacer(); Text("\(Int(current.unmapped[id] ?? 0)) sets").foregroundStyle(.secondary) }
                            }
                        } header: { Text("Not counted: no muscle set") } footer: {
                            Text("Set the muscle on these exercises and they count.")
                        }
                    }
                }
            }
        }
        .navigationTitle("Sets per muscle")
        .navigationBarTitleDisplayMode(.inline)
    }
}
