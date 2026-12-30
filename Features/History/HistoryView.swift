import SwiftUI
import SwiftData

// MARK: - History List

struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var showBlockRecap = false
    /// Read and built when this tab shows and the data has changed (see `TabData`): the rows and their texts once, not per body.
    @StateObject private var data = TabData<HistoryData>()

    private struct Row {
        let history: SessionHistory
        let text: (title: String, subtitle: String)
    }

    private struct HistoryData {
        let groups: [(date: Date, rows: [Row])]
        let activeMeso: MesoBlock?
    }

    /// The block the recap opens: the active regular block (a maintenance block is a recap target too when it is the active one).
    private var activeMeso: MesoBlock? { data.value?.activeMeso.flatMap { $0.isDeleted || $0.modelContext == nil ? nil : $0 } }

    /// Grouped by day for headers like "December 9, 2025".
    private func read() -> HistoryData {
        RecomputeCounter.count("history", modelContext)
        let history = (try? modelContext.fetch(FetchDescriptor<SessionHistory>(sortBy: [SortDescriptor(\SessionHistory.date, order: .reverse)]))) ?? []
        let sources = (try? modelContext.fetch(FetchDescriptor<Session>())) ?? []
        let byID = Dictionary(sources.compactMap { s in s.id.map { ($0, s) } }, uniquingKeysWith: { first, _ in first })
        let positions = Session.positionsInWeek(sources)      // once for all rows, not a week sorted per row
        let blocks = (try? modelContext.fetch(FetchDescriptor<MesoBlock>())) ?? []
        let calendar = Calendar.current
        let groups = Dictionary(grouping: history) { calendar.startOfDay(for: $0.date) }
            .map { day, entries in
                (date: day, rows: entries.sorted { $0.date > $1.date }
                    .map { Row(history: $0, text: HistoryRowText.make(history: $0, session: $0.sessionId.flatMap { byID[$0] }, position: { positions[$0.persistentModelID] })) })
            }
            .sorted { $0.date > $1.date }
        return HistoryData(groups: groups, activeMeso: blocks.filter { $0.status == .active }.max { $0.startDate < $1.startDate })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                // Lazy: a long history builds only the rows near the screen.
                LazyVStack(alignment: .leading, spacing: 24) {

                    if let meso = activeMeso {
                        Button { showBlockRecap = true } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Block recap")
                                    .font(.headline)

                                Text("\(meso.name): this block so far, mid-block included. Lifts, weekly sets per muscle, sessions done.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 20)
                                    .fill(Color(.secondarySystemBackground))
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("blockRecapCard")
                    }

                    if let groups = data.value?.groups {
                        if groups.isEmpty {
                            Text("No history yet.")
                                .font(.headline)
                                .padding(.top, 12)

                            Text("Complete a session from the Today tab and it will appear here.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(groups, id: \.date) { group in
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(group.date, format: .dateTime.month(.wide).day().year())
                                        .font(.headline)
                                        .foregroundStyle(.secondary)

                                    ForEach(group.rows.filter { !$0.history.isDeleted && $0.history.modelContext != nil }, id: \.history.persistentModelID) { row in
                                        NavigationLink {
                                            HistoryDayDetailView(history: row.history)
                                        } label: {
                                            HistoryRow(history: row.history, text: row.text)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .clearsFloatingTabBar()
            .navigationTitle("History")
            .computes(data) { read() }
            .task { await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: modelContext) }
            .sheet(isPresented: $showBlockRecap) {
                if let meso = activeMeso {
                    // "New program from template" needs the Today tab's onboarding flow, so it is not offered from here.
                    MesoSummaryView(meso: meso, hostHandlesNewProgram: false) { _ in }
                }
            }
        }
    }
}

// MARK: - History Row

/// What a History row says (display only): the workout's name, then "Week N · Day N" and the readiness suffix. The date is the section header's.
enum HistoryRowText {
    static let fallbackTitle = "Workout"

    /// The session's day label (the history snapshot first, then the live session's), or "Workout" when there is none.
    static func title(snapshot: String?, sessionLabel: String?) -> String {
        for raw in [snapshot, sessionLabel] {
            if let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        }
        return fallbackTitle
    }

    /// "Week 11 · Day 1", then " · Poor sleep" when something was flagged. The day is the session's own place in its week (the D of W#D#);
    /// a session outside the program (no programIndex: added or ad-hoc) and a history whose session is gone show the week alone.
    static func subtitle(week: Int, day: Int?, readinessSuffix: String?) -> String {
        var s = day.map { "Week \(week) · Day \($0)" } ?? "Week \(week)"
        if let readinessSuffix, !readinessSuffix.isEmpty { s += " " + readinessSuffix }
        return s
    }

    static func make(history: SessionHistory, session: Session?,
                     position: (Session) -> Int? = { $0.positionInWeek }) -> (title: String, subtitle: String) {
        let suffix = session.flatMap { ReadinessText.historySuffix(reasons: $0.readinessReasons, shortOnTime: $0.shortOnTime ?? false, reduced: $0.isReduced == true) }
        return (title(snapshot: history.dayLabelSnapshot, sessionLabel: session?.dayLabel),
                subtitle(week: session?.weekIndex ?? history.weekIndex, day: session?.programIndex == nil ? nil : session.flatMap(position), readinessSuffix: suffix))
    }
}

private struct HistoryRow: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.loadUnit) private var unit
    let history: SessionHistory
    let text: (title: String, subtitle: String)

    var body: some View {
        let _ = RecomputeCounter.count("historyRow", modelContext)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(text.title)
                    .font(.headline)

                Text(text.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Default sizes: one row, as before. Accessibility text sizes: one line each, stacked, never broken letter by letter
            // (a line scales down a little rather than wrapping).
            let stats: [(String, String)] = [
                ("\(history.totalExercises) lifts", "dumbbell"),
                ("\(history.totalSets) sets", "square.grid.2x2"),
                ("\(LoadFormatter(unit: unit).volumeIntGrouped(history.totalVolume)) \(unit.label)", "scalemass"),
            ]
            Group {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(stats, id: \.1) { stat in
                            Label(stat.0, systemImage: stat.1).lineLimit(1).minimumScaleFactor(0.8)
                        }
                    }
                } else {
                    HStack(spacing: 16) {
                        ForEach(stats, id: \.1) { stat in Label(stat.0, systemImage: stat.1) }
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color(.secondarySystemBackground))
        )
    }
}

// MARK: - Per-set detail structs (UI-only)

private struct HistorySetDetail: Identifiable {
    let id = UUID()
    let index: Int
    let load: Double
    let reps: Int
    let rir: Int?
    let isSkipped: Bool
    let feedback: SetFeedback
    let pumpRating: PumpRating
    let exerciseId: String

    let rpUsed: Bool
    let rpPattern: String
    /// A top-set row: labelled "Top set" instead of "Set N".
    var isTop: Bool = false
    var unit: LoadUnit = .lb

    private var setLabel: String { isTop ? "Top set" : "Set \(index)" }

    private func loadText(_ load: Double) -> String {
        if load == 0, ExerciseCatalog.isBodyweight(exerciseId: exerciseId) { return "BW" }
        return LoadFormatter(unit: unit).setLoad(load)
    }

    var lineText: String {
        if isSkipped {
            let reason: String = {
                switch feedback {
                case .pain: return "pain"
                case .soreness: return "soreness"
                case .disruption: return "disruption"
                case .fatigue: return "fatigue"
                case .none: return "skipped"
                }
            }()
            var s = "\(setLabel) — \(reason) (planned \(loadText(load)) × \(reps)"
            if let rir { s += EffortTracking.plannedSuffix(rir) }
            s += ")"
            return s
        } else {
            var s = "\(setLabel)  \(loadText(load)) × \(reps)"
            s += EffortTracking.loggedSuffix(rir)
            if rpUsed {
                let trimmed = rpPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                s += trimmed.isEmpty ? " (RP)" : " (RP: \(trimmed))"
            }
            if pumpRating != .none {
                s += " · \(pumpRating.label) pump"
            }
            return s
        }
    }
    var displayColor: Color {
            switch feedback {
            case .pain: return Color.red.opacity(0.8)
            case .soreness: return Color.yellow.opacity(0.8)
            case .disruption: return Color.orange.opacity(0.8)
            case .fatigue: return Color.purple.opacity(0.8)
            case .none: return isSkipped ? Color(UIColor.tertiaryLabel) : Color(UIColor.secondaryLabel)
            }
        }
}

private struct HistoryExerciseDetail: Identifiable {
    let id = UUID()
    let name: String
    let primaryMuscle: String?

    let waveLabel: String?
    let prescriptionLabel: String?
    let executionNote: String?
    /// The lifter's note for this exercise in this session (`SessionItem.sessionNote`).
    let sessionNote: String?
    /// The coach's line for this exercise as it was saved when the session finished (`SessionItem.coachNote`).
    var coachNote: String? = nil

    let totalSets: Int
    let totalReps: Int
    let totalVolume: Double
    let sets: [HistorySetDetail]
}

// MARK: - Day Detail

/// Whether a session's page shows the "Workout metrics" (Health) card: only for a performed session. One completed with nothing logged has
/// no workout behind its numbers, and nothing to link.
enum WorkoutMetricsVisibility {
    static func shows(for session: Session) -> Bool { session.isPerformed }
    /// A linked workout, or one removed by hand: removing it does not switch a day to another session.
    static func hasWorkoutMark(_ session: Session) -> Bool { session.hkWorkoutUUID != nil || session.hkWorkoutSetByHand == true }
}

private struct HistoryDayDetailView: View {
    @Environment(\.loadUnit) private var unit
    @Environment(\.modelContext) private var context
    let history: SessionHistory



    private var sourceSession: Session? {
        fetchSourceSession()
    }

    /// "vs last time" against the last same-wave session (display only; nil hides the card).
    private var comparison: SessionRecapComparison? {
        guard let s = sourceSession, s.isPerformed else { return nil }
        let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        return SessionRecapComparison.make(for: s, allSessions: all, customExercises: custom, unit: unit)
    }

    private func waveDisplayName(from raw: String?) -> String? {
        WaveLabels.display(forRaw: raw, meso: sourceSession?.meso)
    }

    private func prescriptionLabel(
        repMin: Int?,
        repMax: Int?,
        rirMin: Int?,
        rirMax: Int?
    ) -> String? {
        var parts: [String] = []

        if let repMin, let repMax {
            parts.append(RepGoalText.text(min: repMin, max: repMax))
        }

        if let rirMin, let rirMax, let rirText = EffortTracking.plannedRangeText(rirMin, rirMax) {
            parts.append(rirText)
        }

        if parts.isEmpty { return nil }
        return parts.joined(separator: " · ")
    }

    private func executionNote(
        intensifierNotes: String?,
        prescriptionNotes: String?
    ) -> String? {
        let intensifier = intensifierNotes?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let intensifier, !intensifier.isEmpty {
            return intensifier
        }

        let prescription = prescriptionNotes?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let prescription, !prescription.isEmpty {
            return prescription
        }

        return nil
    }
    
    private var exerciseDetails: [HistoryExerciseDetail] {
        let bodyWeight = try? context.fetch(FetchDescriptor<UserProfile>()).first?.bodyWeight

        // If we can reconstruct from the original Session, do it (gives per-set loads).
        if let session = sourceSession {
            let vm = SessionScreenViewModel(session: session)

            return vm.exercises.map { uiEx in
                let catalog = ExerciseCatalog.all.first(where: { $0.id == uiEx.exerciseId })
                let primary = catalog?.primaryMuscle.rawValue.capitalized

                let waveLabel = waveDisplayName(from: uiEx.waveRaw)
                    ?? waveDisplayName(from: vm.exercises.compactMap { $0.waveRaw }.first)
                let prescription = prescriptionLabel(
                    repMin: uiEx.repMin,
                    repMax: uiEx.repMax,
                    rirMin: uiEx.targetRIRMin,
                    rirMax: uiEx.targetRIRMax
                )
                let note = executionNote(
                    intensifierNotes: uiEx.intensifierNotes,
                    prescriptionNotes: uiEx.prescriptionNotes
                )

                var totalReps = 0
                var totalVol: Double = 0
                var setDetails: [HistorySetDetail] = []

                // Planned rows plus any later row with a logged set (an extra or top set).
                let rowIndices = LoggedRowSelection.indices(
                    targetSets: min(uiEx.targetSets, uiEx.sets.count),
                    rowCount: uiEx.sets.count,
                    isLogged: { (uiEx.sets[$0].actualReps ?? 0) > 0 }
                )

                for idx in rowIndices {
                    let set = uiEx.sets[idx]

                    let actualReps = set.actualReps ?? 0
                    let actualLoad = set.actualLoad ?? 0

                    let plannedReps = set.plannedReps ?? 0
                    let plannedLoad = set.plannedLoad ?? 0

                    if actualReps > 0 {
                        let rir = set.actualRIR   // logged RIR only; a skipped row below shows its plan, marked "planned"

                        // ✅ If actual load isn't present, fall back to planned load for display + volume.
                        let displayLoad: Double = {
                            if actualLoad > 0 { return actualLoad }
                            if plannedLoad > 0 { return plannedLoad }
                            let eff = E1RMCalculator.effectiveLoad(actualLoad: 0, exerciseId: uiEx.exerciseId, bodyWeight: bodyWeight)
                            if eff > 0 { return eff }
                            return 0
                        }()

                        totalReps += actualReps
                        totalVol += Double(actualReps) * displayLoad

                        setDetails.append(
                                                    HistorySetDetail(
                                                        index: set.index,
                                                        load: displayLoad,
                                                        reps: actualReps,
                                                        rir: rir,
                                                        isSkipped: false,
                                                        feedback: .none,
                                                        pumpRating: set.pumpRating,
                                                        exerciseId: uiEx.exerciseId,
                                                        rpUsed: set.usedRestPause,
                                                        rpPattern: set.restPausePattern,
                                                        isTop: set.isTop,
                                                        unit: unit
                                                    )
                                                )
                    } else if plannedReps > 0 {
                        setDetails.append(
                                                    HistorySetDetail(
                                                        index: set.index,
                                                        load: plannedLoad,
                                                        reps: plannedReps,
                                                        rir: set.plannedRIR,
                                                        isSkipped: true,
                                                        feedback: set.status.feedbackValue,
                                                        pumpRating: .none,
                                                        exerciseId: uiEx.exerciseId,
                                                        rpUsed: false,
                                                        rpPattern: "",
                                                        isTop: set.isTop,
                                                        unit: unit
                                                    )
                                                )
                    }
                }

                return HistoryExerciseDetail(
                    name: uiEx.name,
                    primaryMuscle: primary,
                    waveLabel: waveLabel,
                    prescriptionLabel: prescription,
                    executionNote: note,
                    sessionNote: session.items.first(where: { $0.id == uiEx.itemID })?.sessionNote,
                    coachNote: uiEx.coachMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : uiEx.coachMessage,
                    totalSets: setDetails.filter { !$0.isSkipped }.count,
                    totalReps: totalReps,
                    totalVolume: totalVol,
                    sets: setDetails
                )
            }
        }

        // Fallback: use the persisted summary only (no per-set loads exist in SessionHistoryExercise).
        return history.orderedExercises.map { ex in
            HistoryExerciseDetail(
                name: ex.name,
                primaryMuscle: ex.primaryMuscle,
                waveLabel: nil,
                prescriptionLabel: nil,
                executionNote: nil,
                sessionNote: nil,
                totalSets: ex.sets,
                totalReps: ex.reps,
                totalVolume: ex.volume,
                sets: []
            )
        }
    }

    private var totalReps: Int {
        exerciseDetails.reduce(0) { $0 + $1.totalReps }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                workoutMetricsCard

                if let comparison = comparison {
                    RecapComparisonCard(comparison: comparison)
                }

                if let s = sourceSession {
                    NavigationLink {
                        SessionView(session: s)
                    } label: {
                        Label("Edit this session", systemImage: "pencil")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.bordered)
                }

                exerciseBreakdown
            }
            .padding()
        }
        .navigationTitle(HistoryRowText.title(snapshot: history.dayLabelSnapshot, sessionLabel: sourceSession?.dayLabel))
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Cards

    @Environment(\.dynamicTypeSize) private var typeSize

    /// One label/value pair: label left and value right by default; stacked (the value on one line, the label free to wrap) at
    /// accessibility sizes.
    @ViewBuilder
    private func statLine(_ label: String, _ value: String, valueFont: Font = .caption) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text(value).font(valueFont).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(value).font(valueFont)
            }
        }
    }

    private var headerCard: some View {
        let historyLabel = history.dayLabelSnapshot?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionLabel = sourceSession?.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDayLabel = (historyLabel?.isEmpty == false) ? historyLabel : ((sessionLabel?.isEmpty == false) ? sessionLabel : nil)

        return VStack(alignment: .leading, spacing: 8) {
            if let resolvedDayLabel {
                Text(resolvedDayLabel)
                    .font(.headline)
            }

            Text(history.date, format: .dateTime.month().day().year())
                .font(resolvedDayLabel == nil ? .headline : .subheadline)
                .foregroundStyle(resolvedDayLabel == nil ? .primary : .secondary)

            Text("Week \(history.weekIndex)")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if let blockName = history.mesoBlockNameSnapshot,
               !blockName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(blockName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            // Accessibility text sizes: every stat becomes a label line over a value line (the recap's `statLine` rule), never
            // columns that hyphenate or squeeze.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    statLine("Exercises", "\(history.totalExercises)", valueFont: .headline)
                    statLine("Sets completed", "\(history.totalSets)", valueFont: .headline)
                    statLine("Total volume", LoadFormatter(unit: unit).volumeIntGrouped(history.totalVolume), valueFont: .headline)
                }
            } else {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Exercises").font(.caption).foregroundStyle(.secondary)
                        Text("\(history.totalExercises)").font(.headline)
                    }

                    Spacer()

                    VStack(alignment: .leading) {
                        Text("Sets completed").font(.caption).foregroundStyle(.secondary)
                        Text("\(history.totalSets)").font(.headline)
                    }

                    Spacer()

                    VStack(alignment: .leading) {
                        Text("Total volume").font(.caption).foregroundStyle(.secondary)
                        Text(LoadFormatter(unit: unit).volumeIntGrouped(history.totalVolume)).font(.headline)
                    }
                }
            }

            if let mechLoad = history.mechanicalLoad, mechLoad > 0 {
                statLine("Mechanical load", LoadFormatter(unit: unit).whole(mechLoad))
            }

            if totalReps > 0 {
                statLine("Total reps", "\(totalReps)")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color(.systemBackground))
        )
    }

    @ViewBuilder
    private var workoutMetricsCard: some View {
        if let s = sourceSession, WorkoutMetricsVisibility.shows(for: s) {
            if s.hkWorkoutUUID == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Workout metrics").font(.headline)
                    if let d = RecapDuration.line(healthLinked: false, healthSeconds: 0, appSeconds: s.appDuration) {
                        metricBlock(title: d.label, value: RecapDuration.text(d.seconds))
                    }
                    if s.hkWorkoutSetByHand == true {
                        Text("This session's workout was removed or moved.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Not linked yet.").font(.caption).foregroundStyle(.secondary)
                        Text("Finish your Apple Watch workout, then tap below to pull in Apple Health metrics.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Button {
                            Task { @MainActor in
                                await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: context)
                                HealthKitWorkoutSummarySyncService.scheduleReread(of: s, in: context)
                            }
                        } label: {
                            Label("Link Apple Health metrics", systemImage: "heart.text.square")
                        }
                        .buttonStyle(.bordered)
                    }

                    WorkoutByHandControls(session: s)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color(.systemBackground))
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Workout metrics").font(.headline)

                    // HR sparklines (only when series exists)
                    if !s.hkHeartRateSeriesBPM.isEmpty, s.hkHeartRateSeriesStepSeconds > 0 {
                        HeartRateSparklineView(
                            title: "Heart rate (workout)",
                            series: s.hkHeartRateSeriesBPM,
                            stepSeconds: s.hkHeartRateSeriesStepSeconds,
                            height: 84
                        )
                    }

                    if let figure = RecoveryFigure.stored(on: s) {
                        // The drop only where the line still fits with it.
                        ViewThatFits(in: .horizontal) {
                            Text(figure.line(withDrop: true)).lineLimit(1)
                            Text(figure.line(withDrop: false))
                        }
                        .font(.subheadline)
                        .accessibilityIdentifier("recoveryFigure")
                    }

                    switch RecoveryDisplay.of(s) {
                    case .graph:
                        HeartRateSparklineView(
                            title: "Recovery (post-workout)",
                            series: s.hkPostWorkoutHeartRateBPM,
                            stepSeconds: s.hkPostWorkoutHeartRateStepSeconds,
                            height: 72
                        )
                    case .notRecorded:
                        Text("Recovery not recorded for this workout")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .nothing:
                        EmptyView()
                    }

                    HStack {
                        if let d = RecapDuration.line(healthLinked: true, healthSeconds: s.hkDuration, appSeconds: nil) {
                            metricBlock(title: d.label, value: RecapDuration.text(d.seconds))
                            Spacer()
                        }
                        metricBlock(title: "Total cals", value: formatNumber(s.hkTotalCalories))
                    }

                    HStack {
                        metricBlock(title: "Active cals", value: formatNumber(s.hkActiveCalories))
                        Spacer()
                        metricBlock(title: "Avg HR", value: formatNumber(s.hkAvgHeartRate))
                        Spacer()
                        metricBlock(title: "Max HR", value: formatNumber(s.hkMaxHeartRate))
                    }

                    WorkoutByHandControls(session: s)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color(.systemBackground))
                )
            }
        } else {
            EmptyView()
        }
    }

    private func metricBlock(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline)
        }
    }

    private func formatNumber(_ value: Double) -> String {
        guard value > 0 else { return "—" }
        return "\(Int(value.rounded()))"
    }

    private var exerciseBreakdown: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("By exercise")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(exerciseDetails.enumerated()), id: \.element.id) { index, ex in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(ex.name)
                            .font(.body)

                        if let wave = ex.waveLabel {
                            Text(wave)
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.blue)
                        }

                        if let prescription = ex.prescriptionLabel {
                            Text(prescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let sn = ex.sessionNote, !sn.isEmpty {
                            Label(sn, systemImage: "square.and.pencil")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if let note = ex.executionNote {
                            Text("\(NoteFields.programNoteLabel): \(note)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .italic()
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        HStack(spacing: 12) {
                            if let primary = ex.primaryMuscle { Text(primary) }
                            Text("Sets: \(ex.totalSets)")
                            Text("Reps: \(ex.totalReps)")
                            Text("Vol: \(LoadFormatter(unit: unit).volumeIntGrouped(ex.totalVolume))")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        if !ex.sets.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                                            ForEach(ex.sets) { set in
                                                                EffortTracking.styledText(set.lineText)
                                                                    .font(.caption2)
                                                                    .foregroundStyle(set.displayColor)
                                                                    .strikethrough(set.isSkipped)
                                                            }
                                                        }
                                                        .padding(.top, 4)
                        }

                        // The coach's line for this exercise, under its sets, as the session showed it.
                        if let coach = ex.coachNote {
                            Text(coach)
                                .font(.caption)
                                .foregroundStyle(.blue)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 2)
                                .accessibilityIdentifier("historyCoachNote")
                        }
                    }
                    .padding(.vertical, 8)

                    if index != exerciseDetails.indices.last {
                        Divider()
                    }
                }
            }
            .padding()
            .recapCardFrame()
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color(.systemBackground))
            )
        }
        .recapCardFrame()
    }

    // MARK: - Session matching

    private func fetchSourceSession() -> Session? {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: history.date)
        let end = calendar.date(byAdding: .day, value: 1, to: start)!

        var descriptor = FetchDescriptor<Session>(
            predicate: #Predicate<Session> { s in
                s.date >= start && s.date < end
            }
        )
        descriptor.fetchLimit = 50

        let matches = (try? context.fetch(descriptor)) ?? []
        guard !matches.isEmpty else { return nil }
        let historyBlockId = history.mesoBlockId

        func hasAnyActuals(_ s: Session) -> Bool {
            for item in s.items {
                if item.actualReps.contains(where: { $0 > 0 }) { return true }
                if item.actualLoads.contains(where: { $0 > 0 }) { return true }
            }
            return false
        }

        func score(_ s: Session) -> Int {
            var x = 0
            if s.status == .completed { x += 100 }
            if hasAnyActuals(s) { x += 50 }
            if WorkoutMetricsVisibility.hasWorkoutMark(s) { x += 10 }
            x += min(10, s.items.count)

            if let historyBlockId, s.meso?.id == historyBlockId {
                x += 500
            }

            return x
        }

        return matches.sorted {
            let a = score($0), b = score($1)
            if a != b { return a > b }
            return $0.date > $1.date
        }.first
    }

    // MARK: - Apply forward

    
}

// MARK: - Preview

struct HistoryView_Previews: PreviewProvider {
    static var previews: some View {
        HistoryView()
            .modelContainer(try! ModelContainer(
                for: Schema([SessionHistory.self, SessionHistoryExercise.self]),
                configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
    }
}
