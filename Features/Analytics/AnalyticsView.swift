import SwiftUI
import SwiftData
import Combine

struct AnalyticsView: View {
    @Environment(\.loadUnit) private var unit
    @Environment(\.modelContext) private var context

    /// Read and built when this tab shows and the data has changed (see `TabData`); the body only lays it out.
    @StateObject private var data = TabData<AnalyticsData>()
    @State private var selectedExerciseId: String? = nil
    @State private var showUnmapped = false
    @State private var showCustomMuscles = false

    struct AnalyticsData {
        let total: Int
        let completed: Int
        let loggedEntries: Int
        let completed7: Int
        let completed30: Int
        let top: [TopExerciseRow]
        let all: [TopExerciseRow]
        let volume: MuscleVolumeSummary?
    }

    private var mesoCutoff: Date {
        Calendar.current.startOfDay(for: MesoLifecycle.activeStartDate)
    }

    var body: some View {
        NavigationStack {
            List {
                summarySection
                MuscleVolumeSection(summary: data.value?.volume, showUnmapped: $showUnmapped, showCustomMuscles: $showCustomMuscles)
                activitySection
                topExercisesSection
                allExercisesSection
            }
            .clearsFloatingTabBar()
            .navigationTitle("Analytics")
            .computes(data, inputs: [AnyHashable(unit), AnyHashable(mesoCutoff)]) { read() }
            .sheet(isPresented: $showCustomMuscles, onDismiss: { DataChanges.shared.announce() }) {
                CustomExerciseMusclesSheet()
            }
            .sheet(isPresented: $showUnmapped, onDismiss: { DataChanges.shared.announce() }) {
                UnmappedExercisesSheet(items: data.value?.volume?.unmapped ?? [])
            }
            .sheet(item: sheetItemBinding) { item in
                ExerciseHistorySheet(
                                    exerciseId: item.exerciseId,
                                    exerciseName: item.exerciseName,
                                    currentWave: nil,
                                    onClose: { selectedExerciseId = nil }
                                )
                                .presentationDetents([.large])
                                .presentationDragIndicator(.hidden)
            }
        }
    }

    private func read() -> AnalyticsData { Self.current(in: context, unit: unit, mesoCutoff: mesoCutoff) }

    /// The computed rows and volume, kept for the store between appearances of this screen and computed again only when something
    /// they are computed from has changed.
    static func current(in context: ModelContext, unit: LoadUnit, mesoCutoff: Date) -> AnalyticsData {
        _ = ExerciseCatalog.all      // notices a change to the custom exercises, which `mergeCount` then shows
        let key = AnalyticsCache.Key(generation: DataChanges.shared.generation(of: context.container), unit: unit, mesoCutoff: mesoCutoff,
                                     day: Calendar.current.startOfDay(for: Date()), catalog: ExerciseCatalog.mergeCount)
        return AnalyticsCache.value(for: context.container, key: key) {
            RecomputeCounter.count("analytics", context)
            return compute(in: context, unit: unit, mesoCutoff: mesoCutoff)
        }
    }

    static func compute(in context: ModelContext, unit: LoadUnit, mesoCutoff: Date) -> AnalyticsData {
        // Every item in one query, held while the numbers are computed: otherwise each session's items are queried on their own.
        let everyItem = (try? context.fetch(FetchDescriptor<SessionItem>())) ?? []
        defer { withExtendedLifetime(everyItem) {} }
        var newestFirst = FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .reverse)])
        newestFirst.relationshipKeyPathsForPrefetching = [\Session.items]
        let sessions = (try? context.fetch(newestFirst)) ?? []
        let profile = (try? context.fetch(FetchDescriptor<UserProfile>()))?.first
        let customs = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let engine = AnalyticsEngine(sessions: sessions, customExercises: customs, bodyWeight: profile?.bodyWeight)
        let mesoSessions = sessions.filter { $0.date >= mesoCutoff }
        let recent = sessions.filter { $0.isPerformed && $0.date >= cutoff(lastDays: 30, mesoCutoff: mesoCutoff) }
        return AnalyticsData(total: mesoSessions.count,
                             completed: performedCount(sessions, since: mesoCutoff),
                             loggedEntries: computeLoggedExerciseEntryCount(from: mesoSessions),
                             completed7: performedCount(sessions, since: cutoff(lastDays: 7, mesoCutoff: mesoCutoff)),
                             completed30: performedCount(sessions, since: cutoff(lastDays: 30, mesoCutoff: mesoCutoff)),
                             top: buildRows(from: recent, limit: 12, bodyWeight: profile?.bodyWeight, unit: unit),
                             all: buildRows(from: sessions.filter(\.isPerformed), limit: 200, bodyWeight: profile?.bodyWeight, unit: unit),
                             volume: engine.muscleVolume(customs: customs, profile: profile))
    }

    private static func cutoff(lastDays days: Int, mesoCutoff: Date) -> Date {
        let cal = Calendar.current
        let daysCutoff = cal.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        return max(cal.startOfDay(for: daysCutoff), mesoCutoff)
    }

    // MARK: - Sections

    private var summarySection: some View {
        Section("Summary (this meso)") {
            row("Active since", mesoCutoff.formatted(date: .abbreviated, time: .omitted))
            row("Total sessions", "\(data.value?.total ?? 0)")
            row("Completed sessions", "\(data.value?.completed ?? 0)")
            row("Logged exercise entries", "\(data.value?.loggedEntries ?? 0)")
        }
    }

    private var activitySection: some View {
        Section("Activity (this meso)") {
            row("Completed (7 days)", "\(data.value?.completed7 ?? 0)")
            row("Completed (30 days)", "\(data.value?.completed30 ?? 0)")
        }
    }

    private var topExercisesSection: some View {
        Section("Top exercises (last 30 days, this meso)") {
            let rows = data.value?.top ?? []
            if rows.isEmpty {
                Text("No exercise data found.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rows) { r in
                    exerciseButton(r)
                }
            }
        }
    }

    private var allExercisesSection: some View {
        Section("All exercises") {
            let all = data.value?.all ?? []
            if all.isEmpty {
                Text("No exercise data found.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(all) { r in
                    exerciseButton(r)
                }
            }
        }
    }

    private func exerciseButton(_ r: TopExerciseRow) -> some View {
        Button {
            selectedExerciseId = ExerciseCatalog.canonicalExerciseId(for: r.exerciseId)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.exerciseName)
                        .font(.body)
                    Text("\(r.loggedEntries) logged entries")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(LoadFormatter(unit: unit).volumeKText(r.estimatedVolumeK))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Helpers

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
    }

    /// Sessions completed with at least one logged set, dated `cutoff` or later: every "Completed" count on this screen.
    static func performedCount(_ sessions: [Session], since cutoff: Date) -> Int {
        sessions.filter { $0.isPerformed && $0.date >= cutoff }.count
    }

    private static func computeLoggedExerciseEntryCount(from sessions: [Session]) -> Int {
        var count = 0
        for s in sessions {
            for item in s.items {
                let hasLoad = item.actualLoads.contains(where: { $0 > 0 })
                let hasReps = item.actualReps.contains(where: { $0 > 0 })
                if hasLoad || hasReps { count += 1 }
            }
        }
        return count
    }

    private static func buildRows(from sessions: [Session], limit: Int, bodyWeight: Double?, unit: LoadUnit) -> [TopExerciseRow] {
        var map: [String: Accum] = [:]

        for s in sessions {
            for item in s.items {
                let exId = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
                let name = map[exId]?.exerciseName ?? ExerciseCatalog.displayName(for: exId)

                // Hard-set volume at the effective load (Domain/Analytics): warm-ups and skipped rows out, bodyweight sets in.
                let volume = AnalyticsEngine.ItemStats.of(item, bodyWeight: bodyWeight).volume

                let loads = item.actualLoads
                let reps = item.actualReps

                let logged = (loads.contains(where: { $0 > 0 }) || reps.contains(where: { $0 > 0 })) ? 1 : 0

                if map[exId] == nil {
                    map[exId] = Accum(exerciseId: exId, exerciseName: name, loggedEntries: 0, volume: 0)
                }
                map[exId]?.loggedEntries += logged
                map[exId]?.volume += volume
            }
        }

        var rows = map.values.map { a in
            TopExerciseRow(
                exerciseId: a.exerciseId,
                exerciseName: a.exerciseName,
                loggedEntries: a.loggedEntries,
                estimatedVolumeK: LoadFormatter(unit: unit).volumeK(a.volume)
            )
        }
        .sorted(by: Self.listedBefore)

        return rows.count > limit ? Array(rows.prefix(limit)) : rows
    }

    /// Most logged entries first, then most volume. Ties go by name (and id), so they do not move from one computation to the next.
    nonisolated static func listedBefore(_ a: TopExerciseRow, _ b: TopExerciseRow) -> Bool {
        if a.loggedEntries != b.loggedEntries { return a.loggedEntries > b.loggedEntries }
        if a.estimatedVolumeK != b.estimatedVolumeK { return a.estimatedVolumeK > b.estimatedVolumeK }
        return (a.exerciseName, a.exerciseId) < (b.exerciseName, b.exerciseId)
    }

    // MARK: - Models

    private struct Accum {
        let exerciseId: String
        let exerciseName: String
        var loggedEntries: Int
        var volume: Double
    }

    struct TopExerciseRow: Identifiable {
        var id: String { exerciseId }
        let exerciseId: String
        let exerciseName: String
        let loggedEntries: Int
        let estimatedVolumeK: Int
    }

    // MARK: - Sheet plumbing

    private var sheetItemBinding: Binding<ExerciseSheetItem?> {
        Binding<ExerciseSheetItem?>(
            get: {
                guard let id = selectedExerciseId else { return nil }
                let name = ExerciseCatalog.displayName(for: id)
                return ExerciseSheetItem(exerciseId: id, exerciseName: name)
            },
            set: { newValue in
                if newValue == nil { selectedExerciseId = nil }
            }
        )
    }

    struct ExerciseSheetItem: Identifiable {
        var id: String { exerciseId }
        let exerciseId: String
        let exerciseName: String
    }
}


/// `AnalyticsView`'s computed data by store, with what it was computed from.
@MainActor enum AnalyticsCache {
    struct Key: Equatable { let generation: Int; let unit: LoadUnit; let mesoCutoff: Date; let day: Date; let catalog: Int }
    private final class Entry { let key: Key; let data: AnalyticsView.AnalyticsData; init(_ key: Key, _ data: AnalyticsView.AnalyticsData) { self.key = key; self.data = data } }
    private static let kept = NSMapTable<ModelContainer, Entry>.weakToStrongObjects()

    static func value(for container: ModelContainer, key: Key, compute: () -> AnalyticsView.AnalyticsData) -> AnalyticsView.AnalyticsData {
        if let entry = kept.object(forKey: container), entry.key == key { return entry.data }
        let data = compute()
        kept.setObject(Entry(key, data), forKey: container)
        return data
    }
}

// MARK: - Weekly sets per muscle

/// "Weekly sets per muscle" (current block): the average of the last 4 complete, counting weeks vs the lifter's range, the week
/// in progress on its own, a per-week sparkline, adherence markers per week and the exercises that have no muscle mapping yet.
struct MuscleVolumeSection: View {
    let summary: MuscleVolumeSummary?
    @Binding var showUnmapped: Bool
    @Binding var showCustomMuscles: Bool

    var body: some View {
        Section {
            if let s = summary, !s.isEmpty {
                if let week = s.current { ThisWeekSoFar(week: week, ranges: s.ranges) }
                if !s.weeks.isEmpty { adherenceHeader(s) }
                if s.averagedWeeks > 0 {
                    ForEach(s.rows) { row in MuscleVolumeRow(row: row) }
                } else {
                    Text("No complete, counting week in this block yet, so there is no weekly average.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { showUnmapped = true } label: {
                    HStack {
                        Text("Unmapped exercises: \(s.unmapped.count)")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .accessibilityIdentifier("unmappedExercisesRow")
                Button { showCustomMuscles = true } label: {
                    HStack {
                        Text("Custom exercise muscles")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .accessibilityIdentifier("customExerciseMusclesRow")
            } else {
                Text("No completed training in the current block yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Weekly sets per muscle")
        } footer: {
            if let s = summary, !s.isEmpty {
                Text("Hard sets, current block\(s.blockName.map { " (\($0))" } ?? ""). \(Self.averageCaption(s)) Synergists count 0.25–0.5 of a set. Weeks with under 70% of planned sessions done, deload weeks and the week in progress are left out of the average. On each line a solid point is a week in the average and a hollow one is not. Ranges are adjustable in Settings.")
            }
        }
    }

    static func averageCaption(_ s: MuscleVolumeSummary) -> String {
        let kind = s.byMesoWeek ? "meso" : "calendar"
        let now = s.averagedWeeks > 0 && s.averagedWeeks < 4 ? " (\(s.averagedWeeks) so far)" : ""
        return "Average of the last 4 complete, counting \(kind) weeks\(now)."
    }

    private func adherenceHeader(_ s: MuscleVolumeSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(s.windowWeeks.allSatisfy(\.isFlexible) && !s.windowWeeks.isEmpty ? "Last 4 weeks (sessions done)" : "Last 4 weeks (sessions done / planned)")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(Array(s.windowWeeks.enumerated()), id: \.offset) { _, w in
                    VStack(spacing: 2) {
                        Text(w.mesoWeek.map { "Week \($0)" } ?? w.weekStart.formatted(.dateTime.month(.abbreviated).day())).font(.caption2)
                        Text(w.sessionsText)
                            .font(.caption2).fontWeight(.semibold)
                            .foregroundStyle(w.isIncomplete ? Color.orange : (w.hasDeload ? Color.blue : Color.green))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(.secondarySystemBackground)))
                }
            }
        }
        .padding(.vertical, 2)
    }
}

extension MuscleVolume.Status {
    var color: Color {
        switch self {
        case .below: return .orange
        case .within: return .green
        case .above: return .red
        }
    }
}

/// "This week so far": the week in progress, the same on Analytics and the Meso Summary. Each muscle's sets beside its range,
/// with "within" or "above" once they get there; never "below", because the week is not over (`MuscleVolume.soFarStatus`).
struct ThisWeekSoFar: View {
    let week: MuscleWeek
    let ranges: [FineMuscle: MuscleSetRange]

    static func sessionsLine(_ week: MuscleWeek) -> String {
        "\(week.completedSessions) of \(week.plannedSessions) session\(week.plannedSessions == 1 ? "" : "s") done"
    }

    struct Row {
        let muscle: FineMuscle
        let sets: String
        let range: String
        let status: MuscleVolume.Status?
    }

    static func rows(_ week: MuscleWeek, ranges: [FineMuscle: MuscleSetRange]) -> [Row] {
        FineMuscle.allCases.compactMap { m in
            guard let sets = week.sets[m], sets > 0 else { return nil }
            let r = ranges[m] ?? MuscleVolumeRanges.defaults[m] ?? MuscleSetRange(min: 0, max: 0)
            return Row(muscle: m, sets: String(format: "%.1f", sets), range: r.text, status: MuscleVolume.soFarStatus(sets, range: r))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("This week so far").font(.caption.bold())
                Spacer()
                Text(Self.sessionsLine(week)).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Self.rows(week, ranges: ranges), id: \.muscle) { row in
                HStack {
                    Text(row.muscle.displayName).font(.caption)
                    Spacer()
                    Text(row.sets).font(.caption.bold())
                    Text(row.range).font(.caption2).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
                    Text(row.status?.rawValue ?? "").font(.caption2).foregroundStyle(row.status?.color ?? .secondary)
                        .frame(width: 52, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("thisWeekSoFar")
    }
}

struct MuscleVolumeRow: View {
    let row: MuscleVolumeSummary.Row

    private var color: Color { row.status.color }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.muscle.displayName).font(.subheadline)
                Text("range \(row.range.text)")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Sparkline(values: row.series, solid: row.covered, color: color)
                .frame(width: 72, height: 24)
            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%.1f", row.average)).font(.subheadline).fontWeight(.semibold)
                Text(row.status.rawValue).font(.caption2).foregroundStyle(color)
            }
            .frame(width: 52, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A tiny line per complete week: a week the average covers is a solid point, any other a hollow one.
private struct Sparkline: View {
    let values: [Double]
    let solid: [Bool]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let top = max(values.max() ?? 0, 1)
            let n = max(values.count - 1, 1)
            let pts: [CGPoint] = values.enumerated().map { i, v in
                CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(n), y: geo.size.height * (1 - CGFloat(v / top)) * 0.9 + 2)
            }
            ZStack {
                Path { p in
                    for (i, pt) in pts.enumerated() { i == 0 ? p.move(to: pt) : p.addLine(to: pt) }
                }
                .stroke(color.opacity(0.7), lineWidth: 1.5)
                ForEach(Array(pts.enumerated()), id: \.offset) { i, pt in
                    let held = !(i < solid.count && solid[i])
                    Circle()
                        .strokeBorder(color, lineWidth: 1.2)
                        .background(Circle().fill(held ? Color(.systemBackground) : color))
                        .frame(width: 5, height: 5)
                        .position(pt)
                }
            }
        }
    }
}

/// The exercises with hard sets in the block that are in no muscle's total; tap one to map it.
struct UnmappedExercisesSheet: View {
    let items: [MuscleVolumeSummary.Unmapped]
    @Environment(\.dismiss) private var dismiss
    @State private var editing: MappingTarget?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Text("Every exercise in this block is mapped.").foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(items) { item in
                            Button {
                                if item.isEditable { editing = MappingTarget(id: item.id) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name)
                                        Text("\(item.sets) hard sets in this block, in no muscle's total")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if item.isEditable { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                                }
                            }
                            .disabled(!item.isEditable)
                        }
                    } footer: {
                        Text("Pick the muscle each custom exercise trains. You can also swipe a custom exercise right in the exercise picker.")
                    }
                }
            }
            .navigationTitle("Unmapped exercises")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { target in CustomMuscleMappingSheet(exerciseId: target.id) }
        }
    }
}
