// Domain/Programs/PreparedProgramSeeder.swift
import Foundation
import SwiftData

/// Loads `PreparedWaveProgram` into the store: plans it (what will be replaced, which lifts already exist, what refuses it), then
/// seeds it through the same `DUPProgramReplaceService.replacePlannedProgram` every program goes through, and finally re-sizes the
/// opening loads with the next-block start rules.
///
/// It never touches the lifter's profile (goal, experience, equipment stay as they are).
enum PreparedProgramSeeder {

    struct Row: Identifiable, Equatable {
        let day: String
        let slot: Int
        let resolution: PreparedWaveProgram.Resolution
        var id: String { "\(day)-\(slot)" }
    }

    struct Plan {
        let startDay: Date
        let deloadFirst: Bool
        let rows: [Row]
        let replace: DUPProgramReplaceService.Plan
        /// Reasons the program cannot be loaded now; empty when it can.
        let issues: [String]

        var isAllowed: Bool { issues.isEmpty && replace.isAllowed }
        var missing: [Row] { rows.filter { $0.resolution.isMissing } }
        var totalWeeks: Int { PreparedWaveProgram.workingWeeks + (deloadFirst ? 1 : 0) }
    }

    /// What `apply` did to the opening loads.
    struct LoadSummary: Equatable {
        /// Items whose load the next-block start rule (or the deload rule) set.
        var sized = 0
        /// Items left on the history anchor the seeder had already written.
        var anchored = 0
        /// Items with no load (no history, or bodyweight).
        var empty = 0
        /// Where each distinct (lift, reps, RIR, deload) load came from.
        var sources: [LoadSource] = []
    }

    /// One opening load and its origin: "peak95" / "peak90" / "peak85" (the previous block's peak x its verdict share), "history"
    /// (decay-weighted history), "fixed", "bodyweight", "none"; or for a deload week the `DeloadRule` basis ("rir", "cap", ...).
    struct LoadSource: Equatable {
        let exerciseId: String
        let reps: Int
        let rir: Int
        let isDeload: Bool
        let load: Double
        let source: String
        /// Deload only: the lift's latest working load and the 0.95 cap the rule applied.
        let workingLoad: Double?
        let capLoad: Double?
    }

    enum SeedError: LocalizedError {
        case refused(String)
        var errorDescription: String? { if case .refused(let m) = self { return m } else { return nil } }
    }

    // MARK: - Plan

    static func plan(startDate: Date, deloadFirst: Bool, context: ModelContext,
                     calendar: Calendar = .current, now: Date = Date()) -> Plan {
        let startDay = calendar.startOfDay(for: startDate)
        var issues: [String] = []

        if calendar.component(.weekday, from: startDay) != PreparedWaveProgram.trainingWeekdays[0] {
            issues.append("The program starts on a Friday (Fri to Wed, Thursday off). Pick a Friday.")
        }
        if startDay < calendar.startOfDay(for: now) {
            issues.append("The start date is in the past. Pick today or later.")
        }

        // The block being replaced must be finished before the new one starts: replacing archives it, and a session still ahead
        // of it (today or later, before the start) would be left behind in an archived block. Sessions already in the past that
        // were never done are history, as everywhere else in the app (`remainingSessions`), and do not stop it; neither does a
        // session the lifter skipped (`skippedAt`): it is decided, and stays in the archived block as it is.
        let blocks = (try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []
        let today = calendar.startOfDay(for: now)
        let unfinished = blocks.filter { $0.status == .active && !$0.isMaintenance }
            .flatMap(\.sessions)
            .filter { $0.status != .completed && $0.skippedAt == nil && calendar.startOfDay(for: $0.date) >= today && calendar.startOfDay(for: $0.date) < startDay }
            .sorted { $0.date < $1.date }
        if let first = unfinished.first {
            let f = Date.FormatStyle(date: .abbreviated, time: .omitted)
            issues.append("Your current block still has \(unfinished.count) unfinished session\(unfinished.count == 1 ? "" : "s") before \(startDay.formatted(f)) (the first is \(first.date.formatted(f))). Finish or move \(unfinished.count == 1 ? "it" : "them") first; nothing was changed.")
        }

        let catalog = ExerciseCatalog.builtIn + ExerciseCatalog.customExercises(in: context)
        let rows = PreparedWaveProgram.allLifts.map { entry in
            Row(day: PreparedWaveProgram.days[entry.day].title, slot: entry.slot + 1,
                resolution: PreparedWaveProgram.resolve(entry.lift, in: catalog))
        }
        let replace = DUPProgramReplaceService.plan(startDate: startDay, context: context, calendar: calendar)
        return Plan(startDay: startDay, deloadFirst: deloadFirst, rows: rows, replace: replace, issues: issues)
    }

    // MARK: - Apply

    /// Adds the lifts that do not exist, seeds the block as the active one (the previous active block is archived), and sizes the
    /// opening loads. Throws `refused` (nothing written) when the plan does not allow it.
    @discardableResult
    static func apply(startDate: Date, deloadFirst: Bool, context: ModelContext,
                      calendar: Calendar = .current, now: Date = Date()) throws -> LoadSummary {
        let plan = plan(startDate: startDate, deloadFirst: deloadFirst, context: context, calendar: calendar, now: now)
        guard plan.issues.isEmpty else { throw SeedError.refused(plan.issues.joined(separator: " ")) }
        guard plan.replace.isAllowed else { throw SeedError.refused(plan.replace.message) }

        // 1) every lift's id, adding the ones that are missing
        var ids: [[String]] = PreparedWaveProgram.days.map { _ in [] }
        for entry in PreparedWaveProgram.allLifts {
            let catalog = ExerciseCatalog.builtIn + ExerciseCatalog.customExercises(in: context)
            switch PreparedWaveProgram.resolve(entry.lift, in: catalog) {
            case .existing(let id, _):
                ids[entry.day].append(id)
            case .missing(let name):
                let added = ExerciseCatalog.addCustomExercise(name: name, primaryMuscle: entry.lift.muscle,
                                                              isCompound: entry.lift.isCompound, in: context)
                ids[entry.day].append(added.id)
            }
        }

        // 2) seed (archives the active block, deletes the planned sessions on or after the start, anchors loads from history)
        let previous = ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? [])
            .filter { $0.status == .active && !$0.isMaintenance }
            .max { $0.startDate < $1.startDate }
        let template = PreparedWaveProgram.template(exerciseIds: ids, deloadFirst: deloadFirst)
        try DUPProgramReplaceService.replacePlannedProgram(
            startDate: plan.startDay, trainingWeekdays: PreparedWaveProgram.trainingWeekdays,
            context: context, template: template, calendar: calendar)

        // 3) opening loads by the next-block start rules
        let blocks = (try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []
        guard let fresh = blocks.filter({ $0.status == .active && $0.name == PreparedWaveProgram.name }).max(by: { $0.startDate < $1.startDate })
        else { return LoadSummary() }
        let summary = sizeOpeningLoads(of: fresh, previous: previous, context: context, now: now)

        // 4) the same lifecycle bookkeeping every program start does
        MesoLifecycle.confirmStartNewMeso(on: plan.startDay)
        AppStateBridge.setActiveMesoStartDate(plan.startDay, in: context)
        return summary
    }

    // MARK: - Opening loads

    /// Re-sizes every unedited, unlogged item of `fresh`: a working item by `HistorySeedLoad.nextMesoSeed` (the previous block's peak
    /// x its verdict's share, sized for the item's reps and RIR, so each letter gets the load for its own rep range), a deload item
    /// by `DeloadRule`. An item with no usable history keeps whatever the seeder's history anchor wrote.
    @discardableResult
    static func sizeOpeningLoads(of fresh: MesoBlock, previous: MesoBlock?, context: ModelContext, now: Date = Date()) -> LoadSummary {
        let freshIDs = Set(fresh.sessions.map(\.persistentModelID))
        let history = ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { !freshIDs.contains($0.persistentModelID) }
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        let unit = profile?.loadUnit ?? .lb
        let previousSessions = previous?.sessions ?? []

        let verdicts: [String: ExercisePerformanceSummary] = previous.flatMap { old in
            MesoPerformanceAnalyzer.analyze(
                meso: old, allPriorSessions: history.filter { $0.meso?.persistentModelID != old.persistentModelID },
                bodyWeight: profile?.bodyWeight)
        }.map { Dictionary($0.exerciseSummaries.map { ($0.exerciseId, $0) }, uniquingKeysWith: { a, _ in a }) } ?? [:]

        var cache: [String: Double] = [:]
        var sources: [LoadSource] = []
        var summary = LoadSummary()
        for session in fresh.sessions.sorted(by: { $0.date < $1.date }) {
            for item in session.items where !item.planEdited && item.actualLoads.allSatisfy({ $0 == 0 }) {
                // A bodyweight lift (pull-up) carries no planned load: 0 shows "BW" and logs bodyweight. A number here would show as an
                // added load, and the session screen writes 0 back on save anyway.
                if ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: custom) {
                    item.suggestedLoad = 0
                    item.plannedLoadsBySet = Array(repeating: 0, count: max(item.plannedLoadsBySet.count, item.targetSets))
                    summary.empty += 1
                    continue
                }
                let canonical = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
                let isDeload = item.waveRaw?.lowercased() == "deload"
                let reps = isDeload ? (item.repMin ?? item.targetReps) : item.targetReps
                let key = "\(canonical)|\(reps)|\(item.targetRIR)|\(isDeload)"
                let load: Double
                if let hit = cache[key] {
                    load = hit
                } else {
                    let step = UserProfile.loadStep(for: item.exerciseId, profile: profile, unit: unit)
                    if isDeload {
                        let z = DeloadRule.sizing(exerciseId: item.exerciseId, repMin: reps, in: history, profile: profile, unit: unit,
                                                  customExercises: custom, referenceDate: now)
                        load = z.load
                        sources.append(LoadSource(exerciseId: item.exerciseId, reps: reps, rir: item.targetRIR, isDeload: true, load: load,
                                                  source: z.basis.rawValue, workingLoad: z.workingLoad, capLoad: z.capLoad))
                    } else {
                        let v = verdicts[canonical]
                        let gate = SessionItemEditService.nextMesoGate(verdict: v?.verdict, flatForLast: v?.flatForLast ?? 0,
                                                                       fallback: SessionItemEditService.nextMesoPeakFactor)
                        let seed = HistorySeedLoad.nextMesoSeed(
                            for: item.exerciseId, goalReps: reps, targetRIR: item.targetRIR, previousMeso: previousSessions,
                            allSessions: history, loadIncrement: step, unit: unit, bodyWeight: profile?.bodyWeight,
                            isFixedLoad: UserProfile.isProgressionExempt(exerciseId: item.exerciseId, profile: profile),
                            factor: gate.factor, customExercises: custom, referenceDate: now)
                        load = UserProfile.clampedLoad(seed.load, exerciseId: item.exerciseId, profile: profile, customExercises: custom)
                        sources.append(LoadSource(exerciseId: item.exerciseId, reps: reps, rir: item.targetRIR, isDeload: false, load: load,
                                                  source: seed.source.label(factor: gate.factor), workingLoad: nil, capLoad: nil))
                    }
                    cache[key] = load
                }
                if load > 0 {
                    item.suggestedLoad = load
                    item.plannedLoadsBySet = Array(repeating: load, count: max(item.plannedLoadsBySet.count, item.targetSets))
                    summary.sized += 1
                } else if item.suggestedLoad > 0 {
                    summary.anchored += 1
                } else {
                    summary.empty += 1
                }
            }
        }
        summary.sources = sources
        try? context.save()
        return summary
    }
}
