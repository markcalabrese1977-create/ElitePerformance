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
        /// Reasons the program cannot be loaded at all (not even by skipping): a wrong start day, a started or logged session in the way.
        let hardIssues: [String]
        /// Planned, unlogged, unskipped sessions of the current block dated from today up to the start. They stop a plain load; the
        /// loader can skip them (`apply(skipping:)`) on the lifter's confirmation. Completed, in-progress and logged sessions are never here.
        let toSkip: [Session]
        let startFormat = Date.FormatStyle(date: .abbreviated, time: .omitted)

        /// Everything that stops a plain load: the hard issues, and the sessions that would have to be skipped.
        var issues: [String] {
            guard let first = toSkip.first else { return hardIssues }
            let n = toSkip.count
            if replace.byProgramOrder {
                return hardIssues + ["Your current block still has \(n) session\(n == 1 ? "" : "s") to do. Finish \(n == 1 ? "it" : "them") first; nothing was changed."]
            }
            return hardIssues + ["Your current block still has \(n) unfinished session\(n == 1 ? "" : "s") before \(startDay.formatted(startFormat)) (the first is \(first.date.formatted(startFormat))). Finish or move \(n == 1 ? "it" : "them") first; nothing was changed."]
        }

        var isAllowed: Bool { issues.isEmpty && replace.isAllowed }
        /// Nothing but skippable sessions stands in the way: the loader may offer "Skip these N sessions and load".
        var canSkipAndLoad: Bool { !toSkip.isEmpty && hardIssues.isEmpty && replace.isAllowed }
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

    /// One opening load and its origin: "peak95", "peak86" ... (the previous block's best x the share the rule left), "history"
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
        var hard: [String] = []

        if calendar.component(.weekday, from: startDay) != PreparedWaveProgram.trainingWeekdays[0] {
            hard.append("The program starts on a Friday (Fri to Wed, Thursday off). Pick a Friday.")
        }
        if startDay < calendar.startOfDay(for: now) {
            hard.append("The start date is in the past. Pick today or later.")
        }

        // The block being replaced must be finished before the new one starts: replacing archives it, and a session still ahead
        // of it (today or later, before the start) would be left behind in an archived block. Sessions already in the past that
        // were never done are history, as everywhere else in the app (`remainingSessions`), and do not stop it; neither does a
        // session the lifter skipped (`skippedAt`): it is decided, and stays in the archived block as it is.
        let blocks = (try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []
        let today = calendar.startOfDay(for: now)
        let unfinished = blocks.filter { $0.status == .active && !$0.isMaintenance }
            .flatMap(\.sessions)
            .filter {
                // Fixed days: the unfinished ones between today and the start. Flexible: everything still to do, whatever its date.
                ProgramOrder.isReplaced($0, byDate: $0.status != .completed && $0.skippedAt == nil
                    && calendar.startOfDay(for: $0.date) >= today && calendar.startOfDay(for: $0.date) < startDay)
            }
            .sorted { $0.date < $1.date }
        // Only a planned session with nothing logged can be skipped; one that is started (in progress) or has logged data stays a hard stop.
        let skippable = unfinished.filter { $0.status == .planned && SessionEditSafety.isSafeToModify($0) }
        let started = unfinished.filter { !(($0.status == .planned) && SessionEditSafety.isSafeToModify($0)) }
        if let first = started.first {
            let f = Date.FormatStyle(date: .abbreviated, time: .omitted)
            let n = started.count
            let which = first.meso?.style == .flexible ? "of its sessions still to do" : "session\(n == 1 ? "" : "s") before \(startDay.formatted(f))"
            hard.append("Your current block has \(n) \(which) that \(n == 1 ? "is" : "are") started or logged (the first is \(first.date.formatted(f))). Finish \(n == 1 ? "it" : "them") first; nothing was changed.")
        }

        if let waiting = ScheduledBlockService.refusalMessage(in: context) { hard.append(waiting) }

        let catalog = ExerciseCatalog.builtIn + ExerciseCatalog.customExercises(in: context)
        let rows = PreparedWaveProgram.allLifts.map { entry in
            Row(day: PreparedWaveProgram.days[entry.day].title, slot: entry.slot + 1,
                resolution: PreparedWaveProgram.resolve(entry.lift, in: catalog))
        }
        let replace = DUPProgramReplaceService.plan(startDate: startDay, context: context, calendar: calendar, now: now)
        return Plan(startDay: startDay, deloadFirst: deloadFirst, rows: rows, replace: replace, hardIssues: hard, toSkip: skippable)
    }

    // MARK: - Apply

    /// Adds the lifts that do not exist, seeds the block as the active one (the previous active block is archived), and sizes the
    /// opening loads. Throws `refused` (nothing written) when the plan does not allow it.
    ///
    /// `skipping`: the sessions the lifter confirmed to skip (planned, unlogged, dated from today up to the start). They get `skippedAt`
    /// just before the seed; if the plan's list is not exactly this set, or the seed fails, nothing is skipped. Any other
    /// unfinished session (started, logged) still refuses.
    @discardableResult
    static func apply(startDate: Date, deloadFirst: Bool, skipping: Set<UUID>? = nil, context: ModelContext,
                      calendar: Calendar = .current, now: Date = Date()) throws -> LoadSummary {
        let plan = plan(startDate: startDate, deloadFirst: deloadFirst, context: context, calendar: calendar, now: now)
        if let waiting = ScheduledBlockService.refusalMessage(in: context) { throw SeedError.refused(waiting) }
        var skipped: [Session] = []
        if let skipping {
            guard plan.hardIssues.isEmpty else { throw SeedError.refused(plan.hardIssues.joined(separator: " ")) }
            guard Set(plan.toSkip.compactMap(\.id)) == skipping, plan.toSkip.allSatisfy({ $0.id != nil }) else {
                throw SeedError.refused("The sessions to skip changed since you looked. Nothing was changed; open the sheet again.")
            }
            skipped = plan.toSkip
        } else {
            guard plan.issues.isEmpty else { throw SeedError.refused(plan.issues.joined(separator: " ")) }
        }
        guard plan.replace.isAllowed else { throw SeedError.refused(plan.replace.message) }
        for s in skipped { s.skippedAt = now }
        do { return try seed(plan, startDate: startDate, deloadFirst: deloadFirst, context: context, calendar: calendar, now: now) }
        catch {
            for s in skipped { s.skippedAt = nil }
            try? context.save()
            throw error
        }
    }

    private static func seed(_ plan: Plan, startDate: Date, deloadFirst: Bool, context: ModelContext,
                             calendar: Calendar, now: Date) throws -> LoadSummary {
        // 1) every lift's id, adding the ones that are missing
        let ids = resolveLiftIDs(in: context)

        // 2) seed (archives the active block, deletes the planned sessions on or after the start, anchors loads from history)
        // The block whose results size the opening loads is the real previous block: a prepared block that was only seeded (nothing
        // done in it) is the one being replaced, never the previous one.
        let previous = PreviousBlock.resolve(in: context)
        let replacedIDs = Set(((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []).filter { $0.status == .active }.map(\.persistentModelID))
        let template = PreparedWaveProgram.template(exerciseIds: ids, deloadFirst: deloadFirst)
        try DUPProgramReplaceService.replacePlannedProgram(
            startDate: plan.startDay, trainingWeekdays: PreparedWaveProgram.trainingWeekdays,
            context: context, template: template, calendar: calendar, now: now)

        // A replaced block left with no session at all is not kept as an empty archived copy.
        for b in ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []) where replacedIDs.contains(b.persistentModelID) && b.status == .archived && !b.isMaintenance && b.sessions.isEmpty {
            context.delete(b)
        }
        try? context.save()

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


    /// Every lift's id in the template's order, adding the ones the store does not have. An exercise the loader adds, and a custom
    /// one it finds with no muscle set, gets its muscle mapped (see `mapMuscle`), so its sets count in the weekly sets per muscle.
    private static func resolveLiftIDs(in context: ModelContext) -> [[String]] {
        var ids: [[String]] = PreparedWaveProgram.days.map { _ in [] }
        for entry in PreparedWaveProgram.allLifts {
            let catalog = ExerciseCatalog.builtIn + ExerciseCatalog.customExercises(in: context)
            let id: String
            switch PreparedWaveProgram.resolve(entry.lift, in: catalog) {
            case .existing(let existing, _):
                id = existing
            case .missing(let name):
                id = ExerciseCatalog.addCustomExercise(name: name, primaryMuscle: entry.lift.muscle,
                                                       isCompound: entry.lift.isCompound, in: context).id
            }
            ids[entry.day].append(id)
            mapMuscle(exerciseId: id, name: catalog.first { $0.id == id }?.name, coarse: entry.lift.muscle, in: context)
        }
        try? context.save()
        return ids
    }

    /// Sets the fine muscle of a custom exercise that has none (never overwrites one the lifter set): the closest built-in's
    /// shares by name (`MuscleSuggester`), else its coarse group's main muscle. A built-in exercise has its own table row.
    static func mapMuscle(exerciseId: String, name: String?, coarse: MuscleGroup, in context: ModelContext) {
        guard ExerciseMuscleShares.shares(for: exerciseId) == nil,
              let custom = (try? context.fetch(FetchDescriptor<CustomExercise>()))?.first(where: { $0.id == exerciseId }),
              custom.fineMuscleRaw == nil else { return }
        let suggested = MuscleSuggester.suggest(name: name ?? custom.name, coarse: coarse)?.shares
        var shares = suggested ?? [:]
        if shares.isEmpty {
            let main: FineMuscle
            switch coarse {
            case .chest: main = .chest
            case .back: main = .lats
            case .quads: main = .quads
            case .hamstrings: main = .hamstrings
            case .glutes: main = .glutes
            case .shoulders: main = .sideDelts
            case .biceps: main = .biceps
            case .triceps: main = .triceps
            case .calves: main = .calves
            case .core: main = .abs
            case .fullBody: return
            }
            shares = [main: 1.0]
        }
        guard let primary = shares.max(by: { $0.value < $1.value })?.key else { return }
        custom.fineMuscleRaw = primary.rawValue
        let secondary = shares.filter { $0.key != primary && $0.value > 0 && $0.value <= 0.5 }
        custom.fineSecondaryShares = secondary.isEmpty ? nil : Dictionary(uniqueKeysWithValues: secondary.map { ($0.key.rawValue, $0.value) })
    }

    // MARK: - Schedule ahead

    private static func currentIsFlexible(_ context: ModelContext) -> Bool {
        ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []).contains { $0.status == .active && $0.style == .flexible }
    }

    /// The sheet's "What happens" line for a scheduled block: a Flexible current block is never ended by the date.
    static func scheduleText(startDay: Date, context: ModelContext) -> String {
        let day = startDay.formatted(date: .abbreviated, time: .omitted)
        let lead = "The program is seeded now as your next block"
        let edit = "you can view and edit the new block in the Program tab. When it starts, the opening loads are recalculated from your latest data (what you edit stays)"
        if currentIsFlexible(context) {
            return "\(lead). It starts \(day), or once your current block is finished if that is later; you can also end that block then. Until then \(edit). Nothing in your current block is skipped or removed by date."
        }
        return "The program is seeded now as your next block and starts \(day). Your current block and its sessions are not touched until then; you can view and edit the new block in the Program tab. On the start day the opening loads are recalculated from your latest data (what you edit stays), sessions of the old block still unfinished are skipped, and its planned sessions from the start day on are removed."
    }

    static func scheduleConfirmText(startDay: Date, context: ModelContext) -> String {
        let day = startDay.formatted(date: .abbreviated, time: .omitted)
        return currentIsFlexible(context)
            ? "It becomes your active block on \(day), or once your current block is finished if that is later. A backup is taken first."
            : "It becomes your active block on \(day). Your current block keeps running until then. A backup is taken first."
    }

    /// Why a block cannot be scheduled for `startDate`: it must be a Friday after today (a start today is a plain load).
    static func scheduleIssues(startDate: Date, calendar: Calendar = .current, now: Date = Date()) -> [String] {
        let startDay = calendar.startOfDay(for: startDate)
        var issues: [String] = []
        if calendar.component(.weekday, from: startDay) != PreparedWaveProgram.trainingWeekdays[0] {
            issues.append("The program starts on a Friday (Fri to Wed, Thursday off). Pick a Friday.")
        }
        if startDay <= calendar.startOfDay(for: now) { issues.append("A scheduled block starts after today. To start today, load it now.") }
        return issues
    }

    /// Seeds the program as a block that waits for its start date (`ScheduledBlockService`): the current block, its sessions and the
    /// app's active-block bookkeeping are not touched. A block already scheduled is replaced. The opening loads written now are a
    /// preview; they are recalculated from the latest data on the start day, and hand edits win.
    @discardableResult
    static func schedule(startDate: Date, deloadFirst: Bool, context: ModelContext,
                         calendar: Calendar = .current, now: Date = Date()) throws -> LoadSummary {
        let issues = scheduleIssues(startDate: startDate, calendar: calendar, now: now)
        guard issues.isEmpty else { throw SeedError.refused(issues.joined(separator: " ")) }
        if let old = ScheduledBlockService.draft(in: context) {
            guard ScheduledBlockService.discard(old, context: context) else {
                throw SeedError.refused("The block already scheduled has sessions that were started. Nothing was changed.")
            }
        }
        let startDay = calendar.startOfDay(for: startDate)
        let ids = resolveLiftIDs(in: context)
        let template = PreparedWaveProgram.template(exerciseIds: ids, deloadFirst: deloadFirst)
        try DUPProgramSeeder.seed(startDate: startDay, trainingWeekdays: PreparedWaveProgram.trainingWeekdays, context: context,
                                  template: template, calendar: calendar, mesoName: template.name, mesoStatus: .draft,
                                  mesoNotes: "Scheduled via the prepared program loader for \(startDay.formatted(date: .abbreviated, time: .omitted))")
        guard let fresh = ScheduledBlockService.draft(in: context) else { return LoadSummary() }
        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: fresh, context: context)
        let summary = sizeOpeningLoads(of: fresh, previous: PreviousBlock.resolve(excluding: fresh, in: context), context: context, now: now)
        try context.save()
        return summary
    }

    // MARK: - Opening loads

    /// The items of one day that stand in for a template lift. Lifts pair with the template by exercise, never by position, so a reordered
    /// lift is not a swap; one listed twice pairs by position within that exercise. Of the items with no template lift to pair with, as many
    /// as there are template lifts missing are swaps, the earliest first (an added lift sits at the end); the rest were added.
    /// A template lift with no id (`""`) is never counted as missing.
    static func swappedItems(_ items: [SessionItem], template: [String]) -> Set<ObjectIdentifier> {
        var unpaired: [String: Int] = [:]
        for id in template where !id.isEmpty { unpaired[ExerciseCatalog.canonicalExerciseId(for: id), default: 0] += 1 }
        var others: [SessionItem] = []
        for item in items.sorted(by: { $0.order < $1.order }) {
            let id = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
            if let n = unpaired[id], n > 0 { unpaired[id] = n - 1 } else { others.append(item) }
        }
        return Set(others.prefix(unpaired.values.reduce(0, +)).map(ObjectIdentifier.init))
    }

    /// The per-set plan with the working sets set to `load`. Slots beyond the item's sets (a spare slot the session screen keeps) are
    /// left as they are; a fresh seed has none, so it is `load` for every set as before.
    static func resized(_ old: [Double], to load: Double, sets: Int) -> [Double] {
        let n = max(old.count, sets)
        return (0..<n).map { i in i < sets || i >= old.count ? load : old[i] }
    }

    /// Re-sizes every unedited, unlogged item of `fresh`: a working item by the shared rule (`OpeningLoads`, sized for the item's
    /// reps and RIR, so each letter gets the load for its own rep range), a deload item by `DeloadRule`. Preview, schedule, a start today
    /// and activation all come through here, and nothing but the data decides the loads. An item with no usable history keeps whatever
    /// the seeder's history anchor wrote. `savesWhenDone: false` leaves the edits pending for a caller that makes one save of its own (activation).
    @discardableResult
    static func sizeOpeningLoads(of fresh: MesoBlock, previous: MesoBlock?, context: ModelContext, now: Date = Date(),
                                 savesWhenDone: Bool = true) -> LoadSummary {
        let freshIDs = Set(fresh.sessions.map(\.persistentModelID))
        let history = ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { !freshIDs.contains($0.persistentModelID) }
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        let unit = profile?.loadUnit ?? .lb
        let opening = OpeningLoads(previous: previous, history: history, startDate: fresh.startDate, profile: profile, customExercises: custom)

        var cache: [String: (load: Double, row: SizedRecord.Row?)] = [:]
        var sources: [LoadSource] = []
        var summary = LoadSummary()
        // The lifts each day has in the template: an item holding another exercise in place of one of them was swapped by the lifter,
        // which is a hand edit of the plan (the swap carries its own load), so it is left as it is. See `swappedItems`.
        let catalog = ExerciseCatalog.builtIn + ExerciseCatalog.customExercises(in: context)
        var templateIDs: [String: [String]] = [:]
        if fresh.name == PreparedWaveProgram.name {
            for day in PreparedWaveProgram.days {
                templateIDs[day.title] = day.lifts.map { lift in
                    switch PreparedWaveProgram.resolve(lift, in: catalog) { case .existing(let id, _): return id; case .missing: return "" }
                }
            }
        }
        for session in fresh.sessions.sorted(by: { $0.date < $1.date }) {
            let swapped = templateIDs[session.dayLabel ?? ""].map { swappedItems(session.items, template: $0) } ?? []
            for item in session.items where !item.planEdited && item.actualLoads.allSatisfy({ $0 == 0 }) && !swapped.contains(ObjectIdentifier(item)) {
                // A bodyweight lift (pull-up) carries no planned load: 0 shows "BW" and logs bodyweight. A number here would show as an
                // added load, and the session screen writes 0 back on save anyway.
                if ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: custom) {
                    item.suggestedLoad = 0
                    item.plannedLoadsBySet = resized(item.plannedLoadsBySet, to: 0, sets: item.targetSets)
                    summary.empty += 1
                    continue
                }
                let canonical = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
                let isDeload = item.waveRaw?.lowercased() == "deload"
                let reps = isDeload ? (item.repMin ?? item.targetReps) : item.targetReps
                let key = "\(canonical)|\(reps)|\(item.targetRIR)|\(isDeload)"
                let load: Double, row: SizedRecord.Row?
                if let hit = cache[key] {
                    (load, row) = hit
                } else {
                    let step = UserProfile.loadStep(for: item.exerciseId, profile: profile, unit: unit)
                    if isDeload {
                        let z = DeloadRule.sizing(exerciseId: item.exerciseId, repMin: reps, in: history, profile: profile, unit: unit,
                                                  customExercises: custom, referenceDate: now)
                        load = z.load
                        row = z.record(writing: load)
                        sources.append(LoadSource(exerciseId: item.exerciseId, reps: reps, rir: item.targetRIR, isDeload: true, load: load,
                                                  source: z.basis.rawValue, workingLoad: z.workingLoad, capLoad: z.capLoad))
                    } else {
                        let z = opening.size(for: item.exerciseId, goalReps: reps, targetRIR: item.targetRIR)
                        load = z.load
                        row = z.record(writing: load)
                        sources.append(LoadSource(exerciseId: item.exerciseId, reps: reps, rir: item.targetRIR, isDeload: false, load: load,
                                                  source: z.source.label(factor: z.factor), workingLoad: nil, capLoad: nil))
                    }
                    cache[key] = (load, row)
                }
                if load > 0 {
                    item.sizedRecord = SizedRecord(exerciseId: item.exerciseId, backOff: row)
                    item.suggestedLoad = load
                    item.plannedLoadsBySet = resized(item.plannedLoadsBySet, to: load, sets: item.targetSets)
                    summary.sized += 1
                } else if item.suggestedLoad > 0 {
                    summary.anchored += 1
                } else {
                    summary.empty += 1
                }
            }
        }
        summary.sources = sources
        if savesWhenDone { try? context.save() }
        return summary
    }
}
