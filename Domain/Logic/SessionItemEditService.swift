import Foundation
import SwiftData

/// Replaces one exercise with another in the remaining planned sessions of one day type,
/// keeping every wave prescription exactly as it was.
///
/// Two steps, so a UI can show a preview before anything is written:
/// 1. `planReplace` — pure read; lists the sessions that will change, the sessions that will not
///    (with the reason), and a seed load per wave letter.
/// 2. `apply` — re-plans against live state, aborts if the target set moved, writes in one save,
///    verifies the carry-forward chains and the preserved prescription, and rolls back on failure.
///
/// Only the exercise identity and the per-exercise state (loads, logged data, notes) change; the
/// prescription (`waveRaw`, sets, rep/RIR ranges, planned reps/RIR arrays, priority, order,
/// intensifier) is never touched, so `PlanMemoryEngine.nextTargetItem` keeps chaining on the same
/// wave letter and now finds the replacement exercise down the chain.
enum SessionItemEditService {

    enum ReplaceScope {
        case thisSession(Session)
        case allRemaining
    }

    enum RefusalReason: Equatable {
        /// Not `.planned`, or something on it has been logged (see `SessionEditSafety`).
        case unsafe
        /// The session already has the replacement exercise.
        case alreadyContainsReplacement
        /// The block is not the active one.
        case inactiveMeso
        /// `from` and `to` are the same exercise.
        case sameExercise
        /// `.thisSession` was asked for a session that is not on this day type, or has no `from` item.
        case notApplicable
        /// Prescription change: a deload-week item (left alone unless explicitly included).
        case deload
        /// Prescription change: the change would leave this session as it is (already at the bound).
        case noChange
        /// Prescription change for all remaining sessions: the lifter edited this plan by hand, so it is left as it is.
        case planEdited
    }

    struct Refusal {
        let session: Session
        let reason: RefusalReason
    }

    struct Target {
        let session: Session
        let item: SessionItem
        let date: Date
        let weekIndex: Int
        let waveRaw: String?
        /// "4 x 8-12 @ RIR 2-3" — straight from the item's own prescription.
        let prescription: String
        /// Back-off load the replacement starts at (`ReLift`). Nil: nothing to size from (the item starts at 0).
        let seedLoad: Double?
        /// Top-row load (`ReLift`). Nil: no top set, or nothing to size it from.
        let topLoad: Double?
        /// What the two were sized from, stored on the item.
        var sized: SizedRecord? = nil
    }

    struct ReplacePlan {
        let meso: MesoBlock
        let dayLabel: String?
        let fromExerciseId: String      // canonical
        let toExerciseId: String        // canonical
        let scope: ReplaceScope
        let now: Date
        let targets: [Target]
        let refusals: [Refusal]
        /// First target's seed per wave letter (lowercased; "" for items with no wave), for the preview.
        let seedLoadByWave: [String: Double?]
        /// The replacement carries no load: the preview says so instead of asking for one.
        let isBodyweight: Bool
        /// Which row of the outgoing lift in each session: 0 the first, 1 the second.
        var occurrence = 0

        var isApplicable: Bool { !targets.isEmpty }
    }

    enum ReplaceError: Error, Equatable {
        case nothingToReplace
        /// A session in the block is being trained; nothing is edited underneath it.
        case sessionInProgress
        /// The live set of target sessions no longer matches the plan.
        case planStale(planned: Int, live: Int)
        case verificationFailed([String])
        case saveFailed(String)
    }

    /// Test seams (same pattern as `DUPMesoLengthConversion.ApplyHooks`): force the two rollback paths.
    struct ApplyHooks {
        var forceVerificationFailure = false
        var forceSaveFailure = false
        init(forceVerificationFailure: Bool = false, forceSaveFailure: Bool = false) {
            self.forceVerificationFailure = forceVerificationFailure
            self.forceSaveFailure = forceSaveFailure
        }
    }

    private struct ForcedSaveFailure: Error {}

    struct ApplyResult {
        let sessionsChanged: Int
        /// One line per changed session.
        let summary: [String]
    }

    // MARK: - Plan (no writes)

    static func planReplace(
        meso: MesoBlock,
        dayLabel: String?,
        from fromExerciseId: String,
        to toExerciseId: String,
        scope: ReplaceScope,
        context: ModelContext,
        now: Date = Date(),
        occurrence: Int = 0
    ) -> ReplacePlan {
        let from = ExerciseCatalog.canonicalExerciseId(for: fromExerciseId)
        let to = ExerciseCatalog.canonicalExerciseId(for: toExerciseId)
        let startOfToday = Calendar.current.startOfDay(for: now)

        let bodyweight = ExerciseCatalog.isBodyweight(exerciseId: to,
                                                      customExercises: (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? [])
        func plan(_ targets: [Target], _ refusals: [Refusal]) -> ReplacePlan {
            var seeds: [String: Double?] = [:]
            for t in targets {
                let key = t.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                if seeds[key] == nil { seeds[key] = .some(t.seedLoad) }
            }
            return ReplacePlan(meso: meso, dayLabel: dayLabel, fromExerciseId: from, toExerciseId: to,
                               scope: scope, now: now, targets: targets, refusals: refusals, seedLoadByWave: seeds, isBodyweight: bodyweight,
                               occurrence: occurrence)
        }

        // Sessions of this day type that carry the outgoing exercise.
        let selected = selectCandidates(
            meso: meso, dayLabel: dayLabel, exercise: from, scope: scope, startOfToday: startOfToday, occurrence: occurrence
        )
        let candidates = selected.candidates
        var refusals = selected.refusals

        if from == to {
            return plan([], candidates.map { Refusal(session: $0.session, reason: .sameExercise) } + refusals)
        }

        var targets: [Target] = []
        let memo = ReLift.Memo()
        for (session, item) in candidates {
            if let reason = safetyRefusal(meso: meso, session: session) {
                refusals.append(Refusal(session: session, reason: reason)); continue
            }
            if session.items.contains(where: { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == to }) {
                refusals.append(Refusal(session: session, reason: .alreadyContainsReplacement)); continue
            }
            let loads = ReLift.loads(to: to, for: item, in: session, context: context, now: now, memo: memo)
            targets.append(Target(
                session: session, item: item, date: session.date, weekIndex: session.weekIndex,
                waveRaw: item.waveRaw, prescription: prescriptionSummary(item), seedLoad: loads.backOff, topLoad: loads.top,
                sized: SizedRecord(exerciseId: to, backOff: loads.backOffFrom, top: loads.topFrom)
            ))
        }
        return plan(targets, refusals)
    }

    // MARK: - Shared target selection

    /// Sessions of one day type holding `exercise` (canonical id) that are still "remaining": for
    /// `.allRemaining`, everything except completed sessions and missed (planned, not `StillAhead`, nothing
    /// logged) ones; for `.thisSession`, just that session. Safety is checked separately.
    private static func selectCandidates(
        meso: MesoBlock,
        dayLabel: String?,
        exercise: String,
        scope: ReplaceScope,
        startOfToday: Date,
        occurrence: Int = 0
    ) -> (candidates: [(session: Session, item: SessionItem)], refusals: [Refusal]) {
        var candidates: [(session: Session, item: SessionItem)] = []
        var refusals: [Refusal] = []

        // A lift listed more than once: only the row at the chosen position, and no row where a session lists it fewer times.
        func item(in s: Session) -> SessionItem? {
            let rows = s.rows(of: exercise)
            return occurrence < rows.count ? rows[occurrence] : nil
        }

        switch scope {
        case .thisSession(let session):
            if let found = item(in: session),
               session.meso?.persistentModelID == meso.persistentModelID,
               SessionDayLabelMatcher.matches(session.dayLabel, dayLabel) {
                candidates = [(session, found)]
            } else {
                refusals.append(Refusal(session: session, reason: .notApplicable))
            }
        case .allRemaining:
            for s in meso.sessions.sorted(by: { $0.date < $1.date })
            where SessionDayLabelMatcher.matches(s.dayLabel, dayLabel) {
                guard let found = item(in: s) else { continue }
                // History is not "remaining": completed sessions, and planned ones from before today
                // with nothing logged (missed), are simply left alone. Today's session is remaining
                // whatever time of day it is dated.
                if s.status == .completed { continue }
                if s.status == .planned && !StillAhead.holds(s, byDate: s.date >= startOfToday) && !SessionEditSafety.hasLoggedData(s) { continue }
                candidates.append((s, found))
            }
        }
        return (candidates, refusals)
    }

    /// Why a candidate may not be edited: the block is not the active one, or the session is not a
    /// clean planned session.
    private static func safetyRefusal(meso: MesoBlock, session: Session) -> RefusalReason? {
        if meso.status != .active && meso.status != .draft { return .inactiveMeso }   // a scheduled block is editable
        if !SessionEditSafety.isSafeToModify(session) { return .unsafe }
        return nil
    }

    // MARK: - Apply

    @discardableResult
    static func apply(_ plan: ReplacePlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> ApplyResult {
        guard plan.isApplicable else { throw ReplaceError.nothingToReplace }
        guard !plan.meso.sessions.contains(where: { $0.status == .inProgress }) else {
            throw ReplaceError.sessionInProgress
        }

        // rollback() discards every unsaved change, so nothing may be pending when the writes start.
        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        // The plan is a preview; trust only live state. Same inputs, same `now`.
        let live = planReplace(
            meso: plan.meso, dayLabel: plan.dayLabel, from: plan.fromExerciseId, to: plan.toExerciseId,
            scope: plan.scope, context: context, now: plan.now, occurrence: plan.occurrence
        )
        let plannedIDs = plan.targets.map { $0.session.persistentModelID }
        let liveIDs = live.targets.map { $0.session.persistentModelID }
        guard plannedIDs == liveIDs else {
            throw ReplaceError.planStale(planned: plannedIDs.count, live: liveIDs.count)
        }

        // Anything pending belongs to the caller; commit it so a rollback below is exact.
        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let toName = ExerciseCatalog.displayName(for: plan.toExerciseId)
        var before: [PrescriptionSnapshot] = []
        var restorePoints: [ItemRestorePoint] = []
        var summary: [String] = []

        /// `ModelContext.rollback()` discards inserts and deletes but does NOT revert property edits
        /// on live objects (see DUPMesoLengthConversion.Snapshot), so every field this method
        /// overwrites is recorded first and put back by hand before rolling back.
        func abandon() {
            for point in restorePoints { point.restore() }
            context.rollback()
        }

        for target in live.targets {
            let item = target.item
            before.append(PrescriptionSnapshot(item))
            restorePoints.append(ItemRestorePoint(item))

            item.exerciseId = plan.toExerciseId
            item.exerciseNameSnapshot = toName
            item.replacedExerciseId = nil      // the plan has the new lift now: nothing is swapped out
            item.setDrafts = nil      // typed for the old lift

            let sets = max(0, item.targetSets)
            // A top set (its role, range and RIR) survives a replace; its load is the new lift's own.
            let rows = sets + item.topCount
            let seed = target.seedLoad ?? 0
            item.suggestedLoad = seed
            item.sizedRecord = target.sized
            item.plannedLoadsBySet = Array(repeating: seed, count: sets) + Array(repeating: target.topLoad ?? 0, count: item.topCount)

            item.actualLoads = Array(repeating: 0.0, count: rows)
            item.actualReps = Array(repeating: 0, count: rows)
            item.actualRIRs = RIREntry.unsetArray(count: rows)
            item.usedRestPauseFlags = Array(repeating: false, count: rows)
            item.restPausePatternsBySet = Array(repeating: "", count: rows)
            item.dropSetPatternsBySet = Array(repeating: "", count: rows)
            item.setFeedbackBySet = Array(repeating: "", count: rows)
            item.pumpRatingsBySet = Array(repeating: 0, count: rows)
            for log in item.logs { context.delete(log) }
            item.logs = []

            item.isPR = false
            item.isCompleted = false
            item.loadOverrideReasonRaw = nil
            item.nextSuggestedLoad = nil
            item.planEdited = false
            item.loadSizedAt = seed > 0 ? live.now : nil
            item.coachNote = nil
            item.prescriptionNotes = nil
            item.intensifierNotes = nil

            let line = "SessionItemEdit: \(isoDay(target.date)) \(target.session.dayLabel ?? "?") "
                + "wk\(target.weekIndex) wave=\(target.waveRaw ?? "-") "
                + "\(plan.fromExerciseId) -> \(plan.toExerciseId) seed=\(target.seedLoad.map { String($0) } ?? "none")"
            summary.append(line)
            print(line)
        }

        var problems: [String] = []
        for (snap, target) in zip(before, live.targets) {
            problems += snap.differences(from: target.item)
        }
        problems += chainProblems(live.targets, meso: plan.meso, context: context)
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw ReplaceError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw ReplaceError.saveFailed("\(error)")
        }
        return ApplyResult(sessionsChanged: live.targets.count, summary: summary)
    }

    // MARK: - Verification

    /// For each wave letter, the carry-forward lookup from every target must land on the next target
    /// of that letter, so a result logged on the replacement flows to the next occurrence of it.
    private static func chainProblems(_ targets: [Target], meso: MesoBlock, context: ModelContext) -> [String] {
        guard targets.count > 1 else { return [] }
        let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        var byLetter: [String: [Target]] = [:]
        for t in targets {
            byLetter[t.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() ?? "", default: []].append(t)
        }
        var problems: [String] = []
        for (letter, targets) in byLetter {
            // A skipped session takes no carried load, so it is not a link in the chain.
            let group = targets.filter { $0.session.skippedAt == nil }
            // The order carry-forward follows: by date, or by program order on a Flexible block.
            let listed = ProgramOrder.listed(group.map(\.session))
            let chain = meso.style == .flexible
                ? group.sorted { a, b in (listed.firstIndex { $0 === a.session } ?? 0) < (listed.firstIndex { $0 === b.session } ?? 0) }
                : group.sorted { $0.date < $1.date }
            for (current, next) in zip(chain, chain.dropFirst()) {
                let resolved = PlanMemoryEngine.nextTargetItem(for: current.item, after: current.session, in: all)
                if resolved !== next.item {
                    problems.append("chain \(letter.isEmpty ? "(no wave)" : letter) wk\(current.weekIndex) -> expected wk\(next.weekIndex), resolved wk\(resolved.flatMap { r in all.first { $0.items.contains { $0 === r } }?.weekIndex } ?? -1)")
                }
            }
        }
        return problems
    }

    // MARK: - Helpers

    /// Everything the replace must leave alone.
    private struct PrescriptionSnapshot {
        let item: SessionItem
        let waveRaw: String?, priorityRaw: String?, intensifierRaw: String?
        let order: Int, targetReps: Int, targetSets: Int, targetRIR: Int
        let setMin: Int?, setMax: Int?, repMin: Int?, repMax: Int?, rirMin: Int?, rirMax: Int?
        let plannedReps: [Int], plannedRIRs: [Int]

        init(_ i: SessionItem) {
            item = i
            waveRaw = i.waveRaw; priorityRaw = i.priorityRaw; intensifierRaw = i.intensifierRaw
            order = i.order; targetReps = i.targetReps; targetSets = i.targetSets; targetRIR = i.targetRIR
            setMin = i.setMin; setMax = i.setMax; repMin = i.repMin; repMax = i.repMax
            rirMin = i.targetRIRMin; rirMax = i.targetRIRMax
            plannedReps = i.plannedRepsBySet; plannedRIRs = i.plannedRIRsBySet
        }

        func differences(from i: SessionItem) -> [String] {
            var d: [String] = []
            func check<T: Equatable>(_ name: String, _ a: T, _ b: T) { if a != b { d.append("\(name) changed") } }
            check("waveRaw", waveRaw, i.waveRaw); check("priorityRaw", priorityRaw, i.priorityRaw)
            check("intensifierRaw", intensifierRaw, i.intensifierRaw); check("order", order, i.order)
            check("targetReps", targetReps, i.targetReps); check("targetSets", targetSets, i.targetSets)
            check("targetRIR", targetRIR, i.targetRIR); check("setMin", setMin, i.setMin)
            check("setMax", setMax, i.setMax); check("repMin", repMin, i.repMin); check("repMax", repMax, i.repMax)
            check("targetRIRMin", rirMin, i.targetRIRMin); check("targetRIRMax", rirMax, i.targetRIRMax)
            check("plannedRepsBySet", plannedReps, i.plannedRepsBySet)
            check("plannedRIRsBySet", plannedRIRs, i.plannedRIRsBySet)
            let n = max(0, i.targetSets) + i.topCount
            if i.plannedLoadsBySet.count != n { d.append("plannedLoadsBySet not sized to targetSets") }
            return d.map { "\(i.exerciseId): \($0)" }
        }
    }

    /// Every field `apply` overwrites, as it was before the write.
    private struct ItemRestorePoint {
        let item: SessionItem
        let exerciseId: String, name: String?
        let suggestedLoad: Double, plannedLoads: [Double]
        let actualLoads: [Double], actualReps: [Int], actualRIRs: [Int]
        let restPauseFlags: [Bool], restPausePatterns: [String], dropSetPatterns: [String]
        let setFeedback: [String], pumpRatings: [Int]
        let logs: [SetLog]
        let isPR: Bool, isCompleted: Bool, planEdited: Bool
        let loadSizedAt: Date?
        let loadOverrideReasonRaw: String?, nextSuggestedLoad: Double?
        let drafts: Data?
        let coachNote: String?, prescriptionNotes: String?, intensifierNotes: String?
        // Prescription fields (written by changePrescription), and identity fields it must not touch.
        let targetSets: Int, targetReps: Int, targetRIR: Int
        let setMin: Int?, setMax: Int?, repMin: Int?, repMax: Int?, rirMin: Int?, rirMax: Int?
        let plannedReps: [Int], plannedRIRs: [Int]
        let order: Int, waveRaw: String?, priorityRaw: String?, intensifierRaw: String?
        let roles: [String]?, topRepMin: Int?, topRepMax: Int?, topRIR: Int?
        let prescribedSets: Int?

        func keepRowsPastTheEdit() {
            let tops = (roles ?? []).filter { $0 == SessionItem.topRole }.count
            item.keepPlannedRows(loads: plannedLoads, reps: plannedReps, rirs: plannedRIRs, past: targetSets + tops)
        }

        let replacedExerciseId: String?
        let sized: Data?
        init(_ i: SessionItem) {
            item = i
            prescribedSets = i.prescribedSets
            roles = i.setRolesBySet; topRepMin = i.topRepMin; topRepMax = i.topRepMax; topRIR = i.topRIR
            targetSets = i.targetSets; targetReps = i.targetReps; targetRIR = i.targetRIR
            setMin = i.setMin; setMax = i.setMax; repMin = i.repMin; repMax = i.repMax
            rirMin = i.targetRIRMin; rirMax = i.targetRIRMax
            plannedReps = i.plannedRepsBySet; plannedRIRs = i.plannedRIRsBySet
            order = i.order; waveRaw = i.waveRaw; priorityRaw = i.priorityRaw; intensifierRaw = i.intensifierRaw
            exerciseId = i.exerciseId; name = i.exerciseNameSnapshot; replacedExerciseId = i.replacedExerciseId
            sized = i.sizedRecordData
            suggestedLoad = i.suggestedLoad; plannedLoads = i.plannedLoadsBySet
            actualLoads = i.actualLoads; actualReps = i.actualReps; actualRIRs = i.actualRIRs
            restPauseFlags = i.usedRestPauseFlags; restPausePatterns = i.restPausePatternsBySet
            dropSetPatterns = i.dropSetPatternsBySet; setFeedback = i.setFeedbackBySet; pumpRatings = i.pumpRatingsBySet
            logs = i.logs
            drafts = i.setDrafts
            isPR = i.isPR; isCompleted = i.isCompleted; planEdited = i.planEdited; loadSizedAt = i.loadSizedAt
            loadOverrideReasonRaw = i.loadOverrideReasonRaw; nextSuggestedLoad = i.nextSuggestedLoad
            coachNote = i.coachNote; prescriptionNotes = i.prescriptionNotes; intensifierNotes = i.intensifierNotes
        }

        func restore() {
            item.exerciseId = exerciseId; item.exerciseNameSnapshot = name; item.replacedExerciseId = replacedExerciseId
            item.suggestedLoad = suggestedLoad; item.plannedLoadsBySet = plannedLoads
            item.actualLoads = actualLoads; item.actualReps = actualReps; item.actualRIRs = actualRIRs
            item.usedRestPauseFlags = restPauseFlags; item.restPausePatternsBySet = restPausePatterns
            item.dropSetPatternsBySet = dropSetPatterns; item.setFeedbackBySet = setFeedback; item.pumpRatingsBySet = pumpRatings
            item.logs = logs
            item.setDrafts = drafts
            item.isPR = isPR; item.isCompleted = isCompleted; item.planEdited = planEdited; item.loadSizedAt = loadSizedAt
            item.loadOverrideReasonRaw = loadOverrideReasonRaw; item.nextSuggestedLoad = nextSuggestedLoad
            item.coachNote = coachNote; item.prescriptionNotes = prescriptionNotes; item.intensifierNotes = intensifierNotes
            item.targetSets = targetSets; item.targetReps = targetReps; item.targetRIR = targetRIR
            item.setMin = setMin; item.setMax = setMax; item.repMin = repMin; item.repMax = repMax
            item.targetRIRMin = rirMin; item.targetRIRMax = rirMax
            item.plannedRepsBySet = plannedReps; item.plannedRIRsBySet = plannedRIRs
            item.setRolesBySet = roles; item.topRepMin = topRepMin; item.topRepMax = topRepMax; item.topRIR = topRIR
            item.prescribedSets = prescribedSets
            item.sizedRecordData = sized
        }
    }

    private static func prescriptionSummary(_ i: SessionItem) -> String {
        func range(_ lo: Int?, _ hi: Int?, _ fallback: Int) -> String {
            guard let lo, let hi else { return "\(fallback)" }
            return lo == hi ? "\(lo)" : "\(lo)-\(hi)"
        }
        return "\(i.targetSets) x \(range(i.repMin, i.repMax, i.targetReps)) @ RIR \(range(i.targetRIRMin, i.targetRIRMax, i.targetRIR))"
    }

    static func isoDay(_ d: Date) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
}


// MARK: - Change prescription for remaining sessions

/// What to change on an exercise's remaining sessions. Nothing here touches loads' values, the
/// exercise, its wave, order, `planEdited` or anything logged.
/// A top set: `count` rows (the first one is the heaviest, shown first) of `repMin...repMax` reps at `rir`.
struct TopSetSpec: Hashable {
    var count: Int = 1
    var repMin: Int
    var repMax: Int
    var rir: Int

    static let countBounds = 1...3

    var isValid: Bool {
        Self.countBounds.contains(count) && repMin <= repMax
            && PrescriptionChange.repBounds.contains(repMin) && PrescriptionChange.repBounds.contains(repMax)
            && PrescriptionChange.rirBounds.contains(rir)
    }
}

/// Adds or updates the top set, or removes it. Back-off rows are never touched by it.
enum TopSetChange: Equatable {
    case set(TopSetSpec)
    case remove
}

struct PrescriptionChange: Equatable {
    /// Sets to add (+1) or remove (-1) from each session's `targetSets`; clamped to `setBounds`.
    var setDelta: Int?
    /// New rep range; `targetReps` becomes its lower bound (the template's convention).
    var repRange: ClosedRange<Int>?
    /// New RIR range; `targetRIR` becomes its upper bound (the template's convention).
    var rirRange: ClosedRange<Int>?
    /// The note shown under the exercise: nil = unchanged, "" (or only whitespace) = clear it, anything else
    /// replaces it. See `NoteFields` for which stored field it lands in.
    var note: String?
    /// Add / update / remove the top set (nil = leave it as it is).
    var topSet: TopSetChange?

    static let setBounds = 1...6      // the logger shows at most 6 working sets
    static let repBounds = 1...50
    static let rirBounds = 0...5

    init(setDelta: Int? = nil, repRange: ClosedRange<Int>? = nil, rirRange: ClosedRange<Int>? = nil, note: String? = nil,
         topSet: TopSetChange? = nil) {
        self.setDelta = setDelta; self.repRange = repRange; self.rirRange = rirRange; self.note = note
        self.topSet = topSet
    }

    /// The change carries a note and nothing about the plan (sets, reps, effort, top set).
    var isNoteOnly: Bool { note != nil && setDelta == nil && repRange == nil && rirRange == nil && topSet == nil }

    /// At least one part, and every part inside its bounds.
    var isValid: Bool {
        guard setDelta != nil || repRange != nil || rirRange != nil || note != nil || topSet != nil else { return false }
        if case .set(let spec)? = topSet, !spec.isValid { return false }
        if let setDelta, setDelta == 0 { return false }
        if let r = repRange, !(Self.repBounds.contains(r.lowerBound) && Self.repBounds.contains(r.upperBound)) { return false }
        if let r = rirRange, !(Self.rirBounds.contains(r.lowerBound) && Self.rirBounds.contains(r.upperBound)) { return false }
        return true
    }
}

// MARK: - The note under an exercise

// MARK: - Add exercise

extension SessionItemEditService {
    /// The one builder behind "Add exercise" on the session screen and the Program tab: 3 sets of 10 (compound) or 12
    /// (isolation) at RIR 2, with the lift's rep band and last load. A wave block gives the slot its wave prescription
    /// instead; a maintenance block its own. The item is attached to `session`; the caller saves.
    @discardableResult
    static func addExercise(_ catalog: CatalogExercise, to session: Session, context: ModelContext, entry: String) -> SessionItem {
        let load = UserProfile.clampedLoad(
            LoadProjectionService.lastKnownLoad(for: catalog.id, currentSession: session, context: context),
            exerciseId: catalog.id,
            profile: try? context.fetch(FetchDescriptor<UserProfile>()).first
        )
        // The deload-style prescription is how the coaching engine recognizes a maintenance exercise (waveRaw == "deload").
        let isMaintenance = session.meso?.isMaintenance == true
        let sets = isMaintenance ? 2 : 3
        let reps = isMaintenance ? 10 : (catalog.isCompound ? 10 : 12)
        let rir = isMaintenance ? 3 : 2
        let slots = isMaintenance ? 2 : 4

        let item = SessionItem(
            order: (session.items.map(\.order).max() ?? 0) + 1,
            exerciseId: catalog.id,
            exerciseNameSnapshot: catalog.name,
            targetReps: reps,
            targetSets: sets,
            targetRIR: rir,
            suggestedLoad: load,
            plannedRepsBySet: Array(repeating: reps, count: slots),
            plannedLoadsBySet: Array(repeating: load, count: slots),
            plannedRIRsBySet: Array(repeating: rir, count: slots),
            actualReps: Array(repeating: 0, count: slots),
            actualLoads: Array(repeating: 0.0, count: slots),
            actualRIRs: RIREntry.unsetArray(count: slots)
        )
        if isMaintenance {
            item.waveRaw = WaveType.deload.rawValue
            item.priorityRaw = ExercisePriority.standard.rawValue
            item.setMin = 2; item.setMax = 3
            item.repMin = 8; item.repMax = 12
            item.targetRIRMin = 3; item.targetRIRMax = 4
            item.intensifierRaw = IntensifierType.none.rawValue
            item.prescriptionNotes = "Maintenance — hold loads, manage fatigue."
        } else {
            let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
            WaveSlotRestore.restore(item, in: session, allSessions: all, entry: entry)
        }
        item.storeRepBandIfNone()
        session.items.append(item)
        context.insert(item)
        // The new item takes its load now by the startup rules (held, estimated, cross-day), not at the next launch.
        if !isMaintenance { PlaceholderRefresh.refreshNewItem(item, in: context) }
        return item
    }
}

extension SessionItem {
    /// The line the session screen shows under the exercise name: `intensifierNotes` if it has text, else
    /// `prescriptionNotes` (both trimmed). Defined once in `NoteFields.displayed`, which
    /// `SessionView.executionNoteLine` also uses.
    var executionNoteText: String? { NoteFields(self).displayed }
}

/// The two stored note fields of an item, and the rule for changing the note it displays.
///
/// RULE: a new note is written to the field the item currently DISPLAYS (`intensifierNotes` when that has text,
/// otherwise `prescriptionNotes`), and the other field is cleared, so the display can never fall back to older
/// text. Clearing empties both. Leading and trailing whitespace is trimmed.
struct NoteFields: Equatable {
    var intensifier: String?
    var prescription: String?

    init(intensifier: String?, prescription: String?) { self.intensifier = intensifier; self.prescription = prescription }
    init(_ item: SessionItem) { intensifier = item.intensifierNotes; prescription = item.prescriptionNotes }

    /// What the session screen would show for these fields.
    var displayed: String? {
        for raw in [intensifier, prescription] {
            if let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }

    /// The label the session card and History put before the program's own note, so it is never mistaken for the lifter's note.
    static let programNoteLabel = "Program note"

    /// `displayed` with its label: "Program note: Last set to failure."
    var displayedWithLabel: String? { displayed.map { "\(Self.programNoteLabel): \($0)" } }

    static func applying(_ note: String, to item: SessionItem) -> NoteFields {
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return NoteFields(intensifier: nil, prescription: nil) }
        let showsIntensifier = !(item.intensifierNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return showsIntensifier ? NoteFields(intensifier: text, prescription: nil)
                                : NoteFields(intensifier: nil, prescription: text)
    }

    func write(to item: SessionItem) { item.intensifierNotes = intensifier; item.prescriptionNotes = prescription }
}

extension SessionItemEditService {

    /// One session's prescription, as the preview shows it.
    struct PrescriptionValues: Equatable {
        var sets: Int
        var repMin: Int, repMax: Int
        var rirMin: Int, rirMax: Int
        /// The top set, or nil when the item has none.
        var top: TopSetSpec?

        init(sets: Int, repMin: Int, repMax: Int, rirMin: Int, rirMax: Int, top: TopSetSpec? = nil) {
            self.sets = sets; self.repMin = repMin; self.repMax = repMax; self.rirMin = rirMin; self.rirMax = rirMax
            self.top = top
        }

        init(_ item: SessionItem) {
            sets = item.targetSets
            repMin = item.repMin ?? item.targetReps; repMax = item.repMax ?? item.targetReps
            rirMin = item.targetRIRMin ?? item.targetRIR; rirMax = item.targetRIRMax ?? item.targetRIR
            top = item.hasTopSet
                ? TopSetSpec(count: item.topCount, repMin: item.topRepMin ?? repMin, repMax: item.topRepMax ?? repMax,
                             rir: item.topRIR ?? item.targetRIR)
                : nil
        }

        func applying(_ change: PrescriptionChange) -> PrescriptionValues {
            var next = self
            if let d = change.setDelta {
                let bounds = PrescriptionChange.setBounds
                next.sets = min(max(sets + d, bounds.lowerBound), bounds.upperBound)
            }
            if let r = change.repRange {
                next.repMin = r.lowerBound; next.repMax = r.upperBound
            }
            if let r = change.rirRange {
                next.rirMin = r.lowerBound; next.rirMax = r.upperBound
            }
            switch change.topSet {
            case .set(let spec)?: next.top = spec
            case .remove?: next.top = nil
            case nil: break
            }
            return next
        }

        /// "4 x 8-12 @ RIR 2-3"; with a top set "1 x 4-6 @ 2 top + 3 x 6-8 @ 2".
        var text: String {
            func r(_ a: Int, _ b: Int) -> String { a == b ? "\(a)" : "\(a)-\(b)" }
            if let top {
                return "\(top.count) x \(r(top.repMin, top.repMax)) @ \(top.rir) top + \(sets) x \(r(repMin, repMax)) @ \(r(rirMin, rirMax))"
            }
            return "\(sets) x \(r(repMin, repMax)) @ RIR \(r(rirMin, rirMax))"
        }
    }

    struct PrescriptionTarget {
        let session: Session
        let item: SessionItem
        let date: Date
        let weekIndex: Int
        let waveRaw: String?
        let before: PrescriptionValues
        let after: PrescriptionValues
        /// The note the item shows now and what it will show (nil = no line); only meaningful when `changesNote`.
        let beforeNote: String?
        let afterNote: String?
        /// True when the change carries a note (replace or clear), even if the result shows no line.
        let changesNote: Bool
    }

    struct ChangePlan {
        let meso: MesoBlock
        let dayLabel: String?
        let exerciseId: String                 // canonical
        /// Lower-cased wave letters to change ("" = items with no wave); nil = every letter.
        let letters: Set<String>?
        let includeDeload: Bool
        let scope: ReplaceScope
        let change: PrescriptionChange
        let now: Date
        let targets: [PrescriptionTarget]
        let refusals: [Refusal]

        /// "Include it" was chosen: hand-edited sessions are changed like the others.
        var includeEdited = false

        var isApplicable: Bool { !targets.isEmpty }
        /// Sessions skipped because the lifter edited their plan by hand.
        var editedSkipped: Int { refusals.filter { $0.reason == .planEdited }.count }
    }

    /// The notes the scope's copies show now ("" = none), in date order: what the note field starts from. Same selection as the plan,
    /// before any change (every copy counts, hand-edited and deload ones too, since a note-only change reaches them).
    static func notesInScope(meso: MesoBlock, dayLabel: String?, exerciseId: String, letters: Set<String>? = nil,
                             scope: ReplaceScope = .allRemaining, now: Date = Date()) -> [String] {
        let exercise = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let normalizedLetters = letters.map { Set($0.map { $0.lowercased() }) }
        let selected = selectCandidates(meso: meso, dayLabel: dayLabel, exercise: exercise, scope: scope,
                                        startOfToday: Calendar.current.startOfDay(for: now))
        return selected.candidates.sorted { $0.0.date < $1.0.date }.compactMap { session, item in
            if let normalizedLetters, !normalizedLetters.contains(letterKey(item)) { return nil }
            return item.executionNoteText ?? ""
        }
    }

    // MARK: Plan (no writes)

    /// Same target selection and safety as `planReplace`, plus the letter filter and the deload rule.
    /// Deload-week items are refused unless `includeDeload`; a maintenance block has no deload week (its
    /// items carry the deload wave on every session), so the rule does not apply there.
    static func planChangePrescription(
        meso: MesoBlock,
        dayLabel: String?,
        exerciseId: String,
        letters: Set<String>? = nil,
        includeDeload: Bool = false,
        scope: ReplaceScope = .allRemaining,
        change: PrescriptionChange,
        includeEdited: Bool = false,
        now: Date = Date()
    ) -> ChangePlan {
        let exercise = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let normalizedLetters = letters.map { Set($0.map { $0.lowercased() }) }
        let selected = selectCandidates(
            meso: meso, dayLabel: dayLabel, exercise: exercise, scope: scope,
            startOfToday: Calendar.current.startOfDay(for: now)
        )
        var refusals = selected.refusals
        var targets: [PrescriptionTarget] = []

        for (session, item) in selected.candidates where change.isValid {
            let key = letterKey(item)
            if let normalizedLetters, !normalizedLetters.contains(key) { continue }
            // A deload week's prescription is not changed by "every remaining"; a note is not part of it, so a note-only change still reaches it.
            if key == "deload", !includeDeload, !meso.isMaintenance, !change.isNoteOnly {
                refusals.append(Refusal(session: session, reason: .deload)); continue
            }
            // Safety first: a session that cannot be changed at all is never offered as "edited by you, include it".
            if let reason = safetyRefusal(meso: meso, session: session) {
                refusals.append(Refusal(session: session, reason: reason)); continue
            }
            // A hand-edited plan is the lifter's: "all remaining" leaves it and says so (this-session is an explicit edit).
            // A note is not part of the plan the lifter edited: a change that carries ONLY a note still reaches it.
            if case .allRemaining = scope, item.planEdited, !change.isNoteOnly, !includeEdited {
                refusals.append(Refusal(session: session, reason: .planEdited)); continue
            }
            let before = PrescriptionValues(item)
            let after = before.applying(change)
            let noteChanges = change.note.map { NoteFields.applying($0, to: item) != NoteFields(item) } ?? false
            if after == before && !noteChanges {
                refusals.append(Refusal(session: session, reason: .noChange)); continue
            }
            targets.append(PrescriptionTarget(
                session: session, item: item, date: session.date, weekIndex: session.weekIndex,
                waveRaw: item.waveRaw, before: before, after: after,
                beforeNote: item.executionNoteText,
                afterNote: change.note.flatMap { NoteFields.applying($0, to: item).displayed },
                changesNote: change.note != nil
            ))
        }
        return ChangePlan(meso: meso, dayLabel: dayLabel, exerciseId: exercise, letters: normalizedLetters,
                          includeDeload: includeDeload, scope: scope, change: change, now: now,
                          targets: targets, refusals: refusals, includeEdited: includeEdited)
    }

    /// The number of sessions a prescription change in this scope would reach, independent of any particular change:
    /// same selection, letter filter, deload rule, hand-edit refusal and safety refusal as `planChangePrescription`.
    static func sessionsInScope(
        meso: MesoBlock, dayLabel: String?, exerciseId: String, letters: Set<String>? = nil,
        includeDeload: Bool = false, scope: ReplaceScope = .allRemaining, now: Date = Date()
    ) -> Int {
        let exercise = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let normalizedLetters = letters.map { Set($0.map { $0.lowercased() }) }
        let selected = selectCandidates(
            meso: meso, dayLabel: dayLabel, exercise: exercise, scope: scope,
            startOfToday: Calendar.current.startOfDay(for: now)
        )
        var count = 0
        for (session, item) in selected.candidates {
            let key = letterKey(item)
            if let normalizedLetters, !normalizedLetters.contains(key) { continue }
            if key == "deload", !includeDeload, !meso.isMaintenance { continue }
            if case .allRemaining = scope, item.planEdited { continue }
            if safetyRefusal(meso: meso, session: session) != nil { continue }
            count += 1
        }
        return count
    }

    private static func letterKey(_ item: SessionItem) -> String {
        item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }

    // MARK: Apply

    /// Writes the planned change to the live targets, verifies, and saves once; any failure restores
    /// every field and throws, leaving the store as it was.
    @discardableResult
    static func applyChange(_ plan: ChangePlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> ApplyResult {
        guard plan.isApplicable else { throw ReplaceError.nothingToReplace }
        guard !plan.meso.sessions.contains(where: { $0.status == .inProgress }) else {
            throw ReplaceError.sessionInProgress
        }

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        let live = planChangePrescription(
            meso: plan.meso, dayLabel: plan.dayLabel, exerciseId: plan.exerciseId, letters: plan.letters,
            includeDeload: plan.includeDeload, scope: plan.scope, change: plan.change, includeEdited: plan.includeEdited, now: plan.now
        )
        let plannedIDs = plan.targets.map { $0.session.persistentModelID }
        let liveIDs = live.targets.map { $0.session.persistentModelID }
        guard plannedIDs == liveIDs else {
            throw ReplaceError.planStale(planned: plannedIDs.count, live: liveIDs.count)
        }

        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let allSessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        func chainIdentities() -> [ObjectIdentifier?] {
            live.targets.map { t in
                PlanMemoryEngine.nextTargetItem(for: t.item, after: t.session, in: allSessions).map(ObjectIdentifier.init)
            }
        }
        let chainsBefore = chainIdentities()

        let restorePoints = live.targets.map { ItemRestorePoint($0.item) }
        func abandon() {
            for point in restorePoints { point.restore() }
            context.rollback()
        }

        // One seed per apply: the top load at the top reps/RIR, from completed history (back-offs excluded).
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        var seedCache: [TopSetSpec: Double] = [:]
        func topSeed(_ spec: TopSetSpec) -> Double {
            if let hit = seedCache[spec] { return hit }
            let v = UserProfile.clampedLoad(HistorySeedLoad.load(
                for: plan.exerciseId, goalReps: spec.repMin, targetRIR: spec.rir, in: allSessions,
                loadIncrement: profile?.minLoadIncrement ?? UnitAwareRounding.defaultIncrement(unit: profile?.loadUnit ?? .lb), unit: profile?.loadUnit ?? .lb, bodyWeight: profile?.bodyWeight,
                customExercises: custom, referenceDate: plan.now, role: .top
            ) ?? 0, exerciseId: plan.exerciseId, profile: profile, customExercises: custom)
            seedCache[spec] = v
            return v
        }

        var summary: [String] = []
        let change = plan.change
        for target in live.targets {
            let item = target.item
            let sets = target.after.sets
            let fingerprint = item.writeFingerprint()
            defer { item.stampIfChanged(since: fingerprint) }

            if !item.hasTopSet && target.after.top == nil {
                applyBackOffsOnly(item, sets: sets, change: change)
            } else {
                applyWithTop(item, target: target, change: change)
            }

            if let note = change.note { NoteFields.applying(note, to: item).write(to: item) }

            // A newly added top set starts from what history says the lifter can do at the top reps/RIR.
            if target.before.top == nil, let spec = target.after.top, topSeed(spec) > 0 {
                for idx in item.topRowIndices where idx < item.plannedLoadsBySet.count && item.plannedLoadsBySet[idx] == 0 {
                    item.plannedLoadsBySet[idx] = topSeed(spec)
                }
            }

            let line = "SessionItemEdit: \(isoDay(target.date)) \(target.session.dayLabel ?? "?") "
                + "wk\(target.weekIndex) wave=\(target.waveRaw ?? "-") \(plan.exerciseId) "
                + "\(target.before.text) -> \(target.after.text)"
                + (target.changesNote ? " note \(target.beforeNote ?? "-") -> \(target.afterNote ?? "-")" : "")
            summary.append(line)
            print(line)
        }

        var problems: [String] = []
        for (target, point) in zip(live.targets, restorePoints) {
            problems += prescriptionProblems(target, before: point)
        }
        for (idx, (before, after)) in zip(chainsBefore, chainIdentities()).enumerated() where before != after {
            problems.append("carry-forward chain changed for wk\(live.targets[idx].weekIndex)")
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw ReplaceError.verificationFailed(problems)
        }
        // The new prescription is verified; what each item stored past it goes back where it was.
        for point in restorePoints { point.keepRowsPastTheEdit() }
        do {
            if hooks.forceSaveFailure { throw ForcedSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw ReplaceError.saveFailed("\(error)")
        }
        return ApplyResult(sessionsChanged: live.targets.count, summary: summary)
    }

    /// The back-off-only write (an item with no top set before or after): exactly what changePrescription always did.
    private static func applyBackOffsOnly(_ item: SessionItem, sets: Int, change: PrescriptionChange) {
        // The planned arrays keep empty padding slots past the planned sets; a grown count repeats the last PLANNED set (loads, reps, RIR).
        let oldSets = item.targetSets
        func planned<T>(_ a: [T]) -> [T] { oldSets > 0 && a.count > oldSets ? Array(a.prefix(oldSets)) : a }
        if change.setDelta != nil {
            item.setPrescribedSets(sets)
            // The wave's set band widens to include the new count and never narrows.
            if let lo = item.setMin { item.setMin = min(lo, sets) }
            if let hi = item.setMax { item.setMax = max(hi, sets) }
            // Grow = repeat the last set's load, shrink = first N, empty = zeros (as carry-forward does).
            item.plannedLoadsBySet = resized(planned(item.plannedLoadsBySet), to: sets, fallback: 0)
        }
        if let reps = change.repRange {
            item.repMin = reps.lowerBound; item.repMax = reps.upperBound
            item.targetReps = reps.lowerBound
            item.plannedRepsBySet = Array(repeating: item.targetReps, count: sets)
        } else if change.setDelta != nil {
            item.plannedRepsBySet = resized(planned(item.plannedRepsBySet), to: sets, fallback: item.targetReps)
        }
        if let rir = change.rirRange {
            item.targetRIRMin = rir.lowerBound; item.targetRIRMax = rir.upperBound
            item.targetRIR = rir.upperBound
            item.plannedRIRsBySet = Array(repeating: item.targetRIR, count: sets)
        } else if change.setDelta != nil {
            item.plannedRIRsBySet = resized(planned(item.plannedRIRsBySet), to: sets, fallback: item.targetRIR)
        }
    }

    /// The write for an item that has, gains or loses a top set. The back-off segment is the first
    /// `targetSets` non-top rows and is resized exactly as above; the top rows ride at the tail
    /// (`targetSets ..< targetSets + count`) with the roles and the spec in step. Arrays are sized
    /// `sets + topCount`. A top load that already exists is kept (resized); a new top starts at 0 and is
    /// seeded by `seedNewTopLoads`.
    private static func applyWithTop(_ item: SessionItem, target: PrescriptionTarget, change: PrescriptionChange) {
        let oldBackOffs = item.targetSets
        let sets = target.after.sets
        func backOffSegment<T>(_ a: [T]) -> [T] { Array(item.backOffValues(a).prefix(oldBackOffs)) }
        var loads = backOffSegment(item.plannedLoadsBySet)
        var reps = backOffSegment(item.plannedRepsBySet)
        var rirs = backOffSegment(item.plannedRIRsBySet)
        let oldTopLoads = item.topValues(item.plannedLoadsBySet, fallback: 0.0)
        let oldTopReps = item.topValues(item.plannedRepsBySet, fallback: item.topRepMin ?? item.targetReps)
        let oldTopRIRs = item.topValues(item.plannedRIRsBySet, fallback: item.topRIR ?? item.targetRIR)

        if change.setDelta != nil {
            item.setPrescribedSets(sets)
            if let lo = item.setMin { item.setMin = min(lo, sets) }
            if let hi = item.setMax { item.setMax = max(hi, sets) }
            loads = resized(loads, to: sets, fallback: 0)
        }
        if let r = change.repRange {
            item.repMin = r.lowerBound; item.repMax = r.upperBound
            item.targetReps = r.lowerBound
            reps = Array(repeating: item.targetReps, count: sets)
        } else if change.setDelta != nil {
            reps = resized(reps, to: sets, fallback: item.targetReps)
        }
        if let r = change.rirRange {
            item.targetRIRMin = r.lowerBound; item.targetRIRMax = r.upperBound
            item.targetRIR = r.upperBound
            rirs = Array(repeating: item.targetRIR, count: sets)
        } else if change.setDelta != nil {
            rirs = resized(rirs, to: sets, fallback: item.targetRIR)
        }

        guard let spec = target.after.top else {
            // Removed: the top rows, roles and spec go; the back-offs are as above.
            item.plannedLoadsBySet = loads; item.plannedRepsBySet = reps; item.plannedRIRsBySet = rirs
            item.setRoles(nil)
            item.topRepMin = nil; item.topRepMax = nil; item.topRIR = nil
            return
        }
        let specChanged = target.before.top != target.after.top
        let n = spec.count
        let topLoads = resized(oldTopLoads, to: n, fallback: 0)
        let topReps = specChanged ? Array(repeating: spec.repMin, count: n) : resized(oldTopReps, to: n, fallback: spec.repMin)
        let topRIRs = specChanged ? Array(repeating: spec.rir, count: n) : resized(oldTopRIRs, to: n, fallback: spec.rir)
        item.plannedLoadsBySet = loads + topLoads
        item.plannedRepsBySet = reps + topReps
        item.plannedRIRsBySet = rirs + topRIRs
        item.setRoles(SessionItem.roles(backOffs: sets, tops: n))
        item.topRepMin = spec.repMin; item.topRepMax = spec.repMax; item.topRIR = spec.rir
    }

    /// Grow by repeating the last element (`fallback` when empty); shrink to the first `count`.
    static func resized<T>(_ array: [T], to count: Int, fallback: T) -> [T] {
        guard count >= 0 else { return array }
        if array.count == count { return array }
        if array.count > count { return Array(array.prefix(count)) }
        return array + Array(repeating: array.last ?? fallback, count: count - array.count)
    }

    /// The target has exactly the new prescription, and nothing else about the item moved.
    private static func prescriptionProblems(_ target: PrescriptionTarget, before b: ItemRestorePoint) -> [String] {
        let i = target.item
        var d: [String] = []
        func check<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
            if expected != actual { d.append("\(name): expected \(expected), found \(actual)") }
        }
        // New values.
        check("sets", target.after.sets, i.targetSets)
        check("repMin", target.after.repMin, i.repMin ?? i.targetReps)
        check("repMax", target.after.repMax, i.repMax ?? i.targetReps)
        check("rirMin", target.after.rirMin, i.targetRIRMin ?? i.targetRIR)
        check("rirMax", target.after.rirMax, i.targetRIRMax ?? i.targetRIR)
        // Untouched fields.
        check("exerciseId", b.exerciseId, i.exerciseId); check("name", b.name, i.exerciseNameSnapshot)
        check("waveRaw", b.waveRaw, i.waveRaw); check("priorityRaw", b.priorityRaw, i.priorityRaw)
        check("intensifierRaw", b.intensifierRaw, i.intensifierRaw); check("order", b.order, i.order)
        check("suggestedLoad", b.suggestedLoad, i.suggestedLoad)
        check("planEdited", b.planEdited, i.planEdited)
        check("actualLoads", b.actualLoads, i.actualLoads); check("actualReps", b.actualReps, i.actualReps)
        check("actualRIRs", b.actualRIRs, i.actualRIRs)
        check("isCompleted", b.isCompleted, i.isCompleted); check("isPR", b.isPR, i.isPR)
        check("coachNote", b.coachNote, i.coachNote); check("logs", b.logs.count, i.logs.count)
        // Notes: unchanged unless the change carries one; then the display reads exactly the new text and the
        // other field holds nothing to fall back to.
        if target.changesNote {
            check("displayed note", target.afterNote, i.executionNoteText)
            let shown = i.intensifierNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let otherField = shown ? i.prescriptionNotes : i.intensifierNotes
            check("fallback note field", nil, otherField)
        } else {
            check("intensifierNotes", b.intensifierNotes, i.intensifierNotes)
            check("prescriptionNotes", b.prescriptionNotes, i.prescriptionNotes)
        }
        // The set band only widens to include the new count (never narrows) when sets changed.
        let newSets = target.after.sets
        let widenSets = target.after.sets != target.before.sets
        check("setMin", widenSets ? b.setMin.map { min($0, newSets) } : b.setMin, i.setMin)
        check("setMax", widenSets ? b.setMax.map { max($0, newSets) } : b.setMax, i.setMax)
        // Load values: the surviving prefix is unchanged, and the array is sized to the new set count when sets changed.
        if b.roles == nil && target.after.top == nil {
            // Only the PLANNED rows survive unchanged: a padding slot past the old set count is where a grown set lands (it copies the row before).
            let kept = min(b.plannedLoads.count, i.plannedLoadsBySet.count, target.after.sets != target.before.sets ? target.before.sets : Int.max)
            check("plannedLoads prefix", Array(b.plannedLoads.prefix(kept)), Array(i.plannedLoadsBySet.prefix(kept)))
            if target.after.sets != target.before.sets {
                check("plannedLoads count", target.after.sets, i.plannedLoadsBySet.count)
            } else {
                check("plannedLoads", b.plannedLoads, i.plannedLoadsBySet)
            }
        } else {
            // With a top set: back-off loads keep their surviving prefix, the array is back-offs + top rows,
            // the roles say exactly that, and an existing top load is kept when the top set itself is unchanged.
            let wantTops = target.after.top?.count ?? 0
            check("plannedLoads count", target.after.sets + wantTops, i.plannedLoadsBySet.count)
            check("roles", wantTops == 0 ? nil : SessionItem.roles(backOffs: target.after.sets, tops: wantTops), i.setRolesBySet)
            let oldBack = Array(b.plannedLoads.enumerated().filter { !(b.roles?.indices.contains($0.offset) == true && b.roles?[$0.offset] == SessionItem.topRole) }
                .map(\.element).prefix(b.targetSets))
            let keptBack = min(oldBack.count, target.after.sets)
            check("back-off loads prefix", Array(oldBack.prefix(keptBack)), Array(i.plannedLoadsBySet.prefix(keptBack)))
            if let spec = target.after.top {
                check("top spec", [spec.repMin, spec.repMax, spec.rir], [i.topRepMin ?? -1, i.topRepMax ?? -1, i.topRIR ?? -1])
                if target.before.top == target.after.top {
                    let oldTop = b.plannedLoads.enumerated().filter { b.roles?.indices.contains($0.offset) == true && b.roles?[$0.offset] == SessionItem.topRole }.map(\.element)
                    check("top loads kept", oldTop, Array(i.plannedLoadsBySet.suffix(oldTop.count)))
                }
            } else {
                check("top spec cleared", [Int?.none, .none, .none], [i.topRepMin, i.topRepMax, i.topRIR])
            }
        }
        return d.map { "\(i.exerciseId) wk\(target.weekIndex): \($0)" }
    }
}


// MARK: - Insert a deload week

/// Inserts a deload week into the active block at the first week that has not started, and pushes
/// every later planned session back one week. Same shape as the other edits: a pure `plan…` for the
/// preview, then `insertDeloadWeek`, which re-plans against live state, writes, verifies the
/// carry-forward chains and the shifted schedule, and saves once (or restores every field and throws).
extension SessionItemEditService {

    /// Deload prescription: half the sets (at least one), the same rep range, 3-4 RIR (the target is RIR 4; see `DeloadRule`).
    static let deloadRIRRange = 3...DeloadRule.rir
    static let deloadWaveRaw = "deload"

    enum InsertDeloadRefusal: Equatable {
        /// The block is not the active one.
        case inactiveMeso
        /// A session in the block is being trained.
        case sessionInProgress
        /// No week is entirely planned, untouched and dated today or later.
        case noEligibleWeek
        /// The week asked for is started, logged, in the past, already a deload, or not in the block.
        case weekNotEligible
        /// A session in or after the insertion week is already completed, so the weeks cannot shift cleanly.
        case laterSessionCompleted
        /// A shifted session would land on a day another session already occupies (see `collisions`).
        case dateCollision
    }

    enum InsertDeloadError: Error, Equatable {
        case refused(InsertDeloadRefusal)
        /// The live schedule no longer matches the plan.
        case planStale
        case verificationFailed([String])
        case saveFailed(String)
    }

    struct DeloadItemPlan {
        let source: SessionItem
        let order: Int
        let exerciseId: String
        let sets: Int
        let repMin: Int
        let repMax: Int
        let load: Double
        /// Which side of the min the load landed on, and the numbers behind it (`DeloadRule.sizing`).
        let sizing: DeloadRule.Sizing
        /// "2 x 8-10 @ RIR 3-4"
        var prescription: String {
            "\(sets) x \(repMin == repMax ? "\(repMin)" : "\(repMin)-\(repMax)") @ RIR \(deloadRIRRange.lowerBound)-\(deloadRIRRange.upperBound)"
        }
    }

    struct DeloadSessionPlan {
        let source: Session
        let date: Date
        let dayLabel: String?
        let items: [DeloadItemPlan]
    }

    struct ShiftedSession {
        let session: Session
        let oldDate: Date
        let newDate: Date
        let oldWeek: Int
        let newWeek: Int
    }

    struct DateCollision {
        /// The session that would move.
        let moved: Session
        /// The session already on the destination day.
        let occupant: Session
        let date: Date
    }

    struct InsertDeloadPlan {
        let meso: MesoBlock
        let now: Date
        /// The week the deload takes (the first week that has not started). Nil when refused for lack of one.
        let weekIndex: Int?
        let deloadSessions: [DeloadSessionPlan]
        let shifted: [ShiftedSession]
        let collisions: [DateCollision]
        let refusal: InsertDeloadRefusal?
        let blockEndBefore: Date?
        let blockEndAfter: Date?
        /// A Flexible block: the dates here are the block laid out again with the deload in it, and `relaid` are the sessions before
        /// the deload that move too.
        var laidOut = false
        var relaid: [ShiftedSession] = []

        var isApplicable: Bool { refusal == nil && weekIndex != nil && !deloadSessions.isEmpty }
    }

    struct InsertDeloadResult {
        let deloadSessionsCreated: Int
        let sessionsShifted: Int
        let summary: [String]
    }

    private struct ForcedInsertSaveFailure: Error {}

    // MARK: Plan (no writes)

    /// Weeks a deload can go in front of: every session planned, untouched, still ahead (`StillAhead`), and not a deload.
    /// A Flexible block also leaves out a week with a later week already trained: the insert would be refused there, and
    /// program order starts at the next unstarted session.
    static func eligibleDeloadWeeks(meso: MesoBlock, now: Date = Date()) -> [Int] {
        let startOfToday = Calendar.current.startOfDay(for: now)
        func isDeloadSession(_ s: Session) -> Bool {
            s.insertedDeload == true || s.items.contains { $0.waveRaw?.lowercased() == deloadWaveRaw }
        }
        let byWeek = Dictionary(grouping: meso.sessions, by: \.weekIndex)
        let lastTrainedWeek = meso.style == .flexible ? meso.sessions.filter { $0.status != .planned }.map(\.weekIndex).max() : nil
        return byWeek.keys.sorted().filter { w in
            w >= (lastTrainedWeek ?? w)
                && byWeek[w]!.allSatisfy { SessionEditSafety.isSafeToModify($0) && StillAhead.holds($0, byDate: $0.date >= startOfToday) && !isDeloadSession($0) }
        }
    }

    /// `week` nil = the first eligible week; an explicit week must be one of `eligibleDeloadWeeks`.
    static func planInsertDeloadWeek(meso: MesoBlock, context: ModelContext, now: Date = Date(), week requested: Int? = nil) -> InsertDeloadPlan {
        let calendar = Calendar.current
        let all = meso.sessions
        let blockEndBefore = all.map(\.date).max()

        func refused(_ reason: InsertDeloadRefusal, week: Int? = nil, collisions: [DateCollision] = []) -> InsertDeloadPlan {
            InsertDeloadPlan(meso: meso, now: now, weekIndex: week, deloadSessions: [], shifted: [],
                             collisions: collisions, refusal: reason,
                             blockEndBefore: blockEndBefore, blockEndAfter: blockEndBefore)
        }

        if meso.status != .active { return refused(.inactiveMeso) }
        if all.contains(where: { $0.status == .inProgress }) { return refused(.sessionInProgress) }

        let eligible = eligibleDeloadWeeks(meso: meso, now: now)
        let byWeek = Dictionary(grouping: all, by: \.weekIndex)
        let chosen: Int?
        if let requested {
            guard eligible.contains(requested) else { return refused(.weekNotEligible, week: requested) }
            chosen = requested
        } else {
            chosen = eligible.first
        }
        guard let week = chosen else { return refused(.noEligibleWeek) }

        if all.contains(where: { $0.weekIndex >= week && $0.status != .planned }) {
            return refused(.laterSessionCompleted, week: week)
        }

        // Every planned session from the insertion week on moves one week later.
        let moving = all.filter { $0.weekIndex >= week }
            .sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
        let shifted: [ShiftedSession] = moving.map { s in
            ShiftedSession(session: s, oldDate: s.date,
                           newDate: calendar.date(byAdding: .day, value: 7, to: s.date) ?? s.date,
                           oldWeek: s.weekIndex, newWeek: s.weekIndex + 1)
        }

        let allSessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []

        // The deload week: W's sessions, same dates, half the volume.
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        let unit = profile?.loadUnit ?? .lb
        let sources = (byWeek[week] ?? []).sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
        let deloadSessions: [DeloadSessionPlan] = sources.map { s in
            let items: [DeloadItemPlan] = s.items.sorted { $0.order < $1.order }.map { i in
                let repMin = i.repMin ?? i.targetReps
                let repMax = i.repMax ?? i.targetReps
                let sizing = DeloadRule.sizing(exerciseId: i.exerciseId, repMin: repMin, in: allSessions, profile: profile,
                                               unit: unit, customExercises: custom, referenceDate: now)
                // A deload is straight sets: the top set is dropped (the new items carry no roles) and the
                // sets and the load come from the back-offs only.
                return DeloadItemPlan(source: i, order: i.order, exerciseId: i.exerciseId,
                                      sets: DeloadRule.sets(forPlanned: i.targetSets), repMin: repMin, repMax: repMax,
                                      load: sizing.load, sizing: sizing)
            }
            return DeloadSessionPlan(source: s, date: s.date, dayLabel: s.dayLabel, items: items)
        }

        // A Flexible block: the whole block laid out with the deload in it. Those are the dates shown, and written.
        let stored = all.map { s -> BlockReschedule.Slot in
            let slot = BlockReschedule.Slot(s)
            if let move = shifted.first(where: { $0.session === s }) { slot.date = move.newDate; slot.weekIndex = move.newWeek }
            return slot
        }
        let added = deloadSessions.map { dp in
            BlockReschedule.Slot(week: week, date: dp.date, dayLabel: dp.dayLabel, programIndex: dp.source.programIndex,
                                 lifts: dp.items.map { ($0.exerciseId, $0.sets) })
        }
        var moved = shifted, deload = deloadSessions, relaid: [ShiftedSession] = []
        let laid = BlockReschedule.relaid(stored + added, of: meso, context: context, now: now)
        if let laid {
            func date(of s: Session) -> Date? { stored.first { $0.session === s }.flatMap { laid[ObjectIdentifier($0)] } }
            moved = shifted.map { ShiftedSession(session: $0.session, oldDate: $0.oldDate, newDate: date(of: $0.session) ?? $0.newDate, oldWeek: $0.oldWeek, newWeek: $0.newWeek) }
            relaid = all.filter { s in !shifted.contains { $0.session === s } }.sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
                .compactMap { s in
                    guard let new = date(of: s), new != s.date else { return nil }
                    return ShiftedSession(session: s, oldDate: s.date, newDate: new, oldWeek: s.weekIndex, newWeek: s.weekIndex)
                }
            deload = zip(deloadSessions, added).map { dp, slot in
                DeloadSessionPlan(source: dp.source, date: laid[ObjectIdentifier(slot)] ?? dp.date, dayLabel: dp.dayLabel, items: dp.items)
            }
        }
        let collisions = shiftCollisions(moved + relaid, among: allSessions, calendar: calendar)
        if !collisions.isEmpty { return refused(.dateCollision, week: week, collisions: collisions) }

        let newDates = Dictionary((moved + relaid).map { ($0.session.persistentModelID, $0.newDate) }, uniquingKeysWith: { a, _ in a })
        let blockEndAfter = laid == nil ? (all.map(\.date) + moved.map(\.newDate)).max()
            : (all.map { newDates[$0.persistentModelID] ?? $0.date } + deload.map(\.date)).max()
        return InsertDeloadPlan(
            meso: meso, now: now, weekIndex: week, deloadSessions: deload, shifted: moved,
            collisions: [], refusal: nil, blockEndBefore: blockEndBefore,
            blockEndAfter: moving.isEmpty ? blockEndBefore : blockEndAfter,
            laidOut: laid != nil, relaid: relaid
        )
    }

    /// Sessions already on a day a moving session is headed to (other than the moving sessions themselves).
    private static func shiftCollisions(_ shifted: [ShiftedSession], among all: [Session], calendar: Calendar) -> [DateCollision] {
        let movingIDs = Set(shifted.map { $0.session.persistentModelID })
        let occupied = Dictionary(grouping: all.filter { !movingIDs.contains($0.persistentModelID) },
                                  by: { calendar.startOfDay(for: $0.date) })
        var out: [DateCollision] = []
        for move in shifted {
            for other in occupied[calendar.startOfDay(for: move.newDate)] ?? [] {
                out.append(DateCollision(moved: move.session, occupant: other, date: move.newDate))
            }
        }
        return out
    }

    /// The most recent logged working load of a fixed-load exercise (deload items excluded), if any.
    static func lastCompletedLoad(for exerciseId: String, in sessions: [Session]) -> Double? {
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        for s in sessions.filter({ $0.status == .completed && $0.countsAsPerformance }).sorted(by: { $0.date > $1.date }) {
            guard let item = s.items.first(where: {
                ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonical
                    && $0.waveRaw?.lowercased() != deloadWaveRaw
            }) else { continue }
            if let load = item.backOffValues(item.actualLoads).last(where: { $0 > 0 }) { return load }
        }
        return nil
    }

    // MARK: Apply

    @discardableResult
    static func insertDeloadWeek(_ plan: InsertDeloadPlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> InsertDeloadResult {
        guard plan.isApplicable, plan.weekIndex != nil else {
            throw InsertDeloadError.refused(plan.refusal ?? .noEligibleWeek)
        }
        let meso = plan.meso

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        // The plan is a preview; trust only live state.
        let live = planInsertDeloadWeek(meso: meso, context: context, now: plan.now, week: plan.weekIndex)
        // The week the preview showed is no longer eligible: the schedule moved under it.
        if live.refusal == .weekNotEligible { throw InsertDeloadError.planStale }
        guard live.isApplicable, let week = live.weekIndex else {
            throw InsertDeloadError.refused(live.refusal ?? .noEligibleWeek)
        }
        guard week == plan.weekIndex,
              live.shifted.map({ $0.session.persistentModelID }) == plan.shifted.map({ $0.session.persistentModelID }),
              live.deloadSessions.map({ $0.source.persistentModelID }) == plan.deloadSessions.map({ $0.source.persistentModelID }),
              !live.laidOut || (live.shifted.map(\.newDate) == plan.shifted.map(\.newDate) && live.deloadSessions.map(\.date) == plan.deloadSessions.map(\.date)
                                && live.relaid.map(\.session.persistentModelID) == plan.relaid.map(\.session.persistentModelID)
                                && live.relaid.map(\.newDate) == plan.relaid.map(\.newDate))
        else { throw InsertDeloadError.planStale }

        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let calendar = Calendar.current

        // Carry-forward chains before: every item already in the block, and where its result flows.
        func everySession() -> [Session] {
            var seen = Set<PersistentIdentifier>()
            return ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { seen.insert($0.persistentModelID).inserted }
                + meso.sessions.filter { seen.insert($0.persistentModelID).inserted }
        }
        // A deload-wave source carries nothing forward (propagation skips deload targets), and its
        // deload -> next-deload link legitimately gains the inserted week, so only working items are checked.
        let chainSources: [(session: Session, item: SessionItem)] =
            meso.sessions.sorted { $0.date < $1.date }
                .flatMap { s in s.items.filter { $0.waveRaw?.lowercased() != deloadWaveRaw }.map { (s, $0) } }
        func chainTargets(_ sessions: [Session]) -> [ObjectIdentifier?] {
            chainSources.map { PlanMemoryEngine.nextTargetItem(for: $0.item, after: $0.session, in: sessions).map(ObjectIdentifier.init) }
        }
        let chainsBefore = chainTargets(everySession())
        let weeksBefore = Set(meso.sessions.map(\.weekIndex))

        // Everything this method overwrites on live objects, so a failure can put it back by hand
        // (rollback() drops inserts but does not revert property edits).
        struct SessionRestore {
            let session: Session; let date: Date; let plannedDate: Date?; let week: Int?; let programIndex: Int?
            init(_ s: Session) { session = s; date = s.date; plannedDate = s.plannedDate; week = s.weekInMeso; programIndex = s.programIndex }
        }
        let otherSessions = meso.sessions.filter { s in !live.shifted.contains { $0.session === s } }
        let restores = (otherSessions + live.shifted.map(\.session)).map(SessionRestore.init)
        let totalWeeksBefore = meso.totalWeeks
        let mesoSessionsBefore = meso.sessions
        var created: [Session] = []
        func abandon() {
            for r in restores { r.session.date = r.date; r.session.plannedDate = r.plannedDate; r.session.weekInMeso = r.week; r.session.programIndex = r.programIndex }
            meso.totalWeeks = totalWeeksBefore
            meso.sessions = mesoSessionsBefore
            for s in created { context.delete(s) }
            context.rollback()
        }

        // 1. The deload sessions, on the insertion week's own dates.
        for dp in live.deloadSessions {
            let items: [SessionItem] = dp.items.map { ip in
                let src = ip.source
                let n = ip.sets
                let item = SessionItem(
                    order: ip.order, exerciseId: ip.exerciseId,
                    exerciseNameSnapshot: src.exerciseNameSnapshot ?? ExerciseCatalog.displayName(for: ip.exerciseId),
                    targetReps: ip.repMin, targetSets: n, targetRIR: deloadRIRRange.upperBound, suggestedLoad: ip.load,
                    waveRaw: deloadWaveRaw, priorityRaw: src.priorityRaw,
                    setMin: src.setMin.map { min($0, n) }, setMax: src.setMax.map { max($0, n) },
                    repMin: ip.repMin, repMax: ip.repMax,
                    targetRIRMin: deloadRIRRange.lowerBound, targetRIRMax: deloadRIRRange.upperBound,
                    intensifierRaw: IntensifierType.none.rawValue,
                    plannedRepsBySet: Array(repeating: ip.repMin, count: n),
                    plannedLoadsBySet: Array(repeating: ip.load, count: n),
                    plannedRIRsBySet: Array(repeating: deloadRIRRange.upperBound, count: n),
                    actualReps: Array(repeating: 0, count: n),
                    actualLoads: Array(repeating: 0.0, count: n),
                    actualRIRs: RIREntry.unsetArray(count: n),
                    usedRestPauseFlags: Array(repeating: false, count: n),
                    restPausePatternsBySet: Array(repeating: "", count: n),
                    dropSetPatternsBySet: Array(repeating: "", count: n),
                    setFeedbackBySet: Array(repeating: "", count: n),
                    pumpRatingsBySet: Array(repeating: 0, count: n)
                )
                return item
            }
            let session = Session(
                date: dp.date, status: .planned,
                sessionNotes: "\(dp.dayLabel ?? "Session") · Deload wave (inserted)",
                weekIndex: week, dayLabel: dp.dayLabel, items: items, programIndex: dp.source.programIndex
            )
            session.insertedDeload = true
            session.meso = meso
            context.insert(session)
            meso.sessions.append(session)
            created.append(session)
        }

        // 2. Everything from that week on moves a week later.
        for move in live.shifted {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }   // unknown stays unknown
            move.session.weekInMeso = move.newWeek
        }
        if let total = totalWeeksBefore { meso.totalWeeks = total + 1 }
        for move in live.relaid {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }
        }

        // 3. programIndex follows date order across the new and moved sessions (a Flexible block: its own program order).
        let affected = (created + live.shifted.map(\.session))
        var renumbered = false
        if let base = (live.shifted.map(\.session) + live.deloadSessions.map(\.source)).compactMap(\.programIndex).min(),
           affected.allSatisfy({ $0.programIndex != nil }) {
            let order = affected.sorted(by: ProgramOrder.numbering)
            for (offset, s) in order.enumerated() { s.programIndex = base + offset }
            renumbered = true
        }

        // 4. Verify before anything is saved.
        var problems: [String] = []
        func check<T: Equatable>(_ what: String, _ expected: T, _ actual: T) {
            if expected != actual { problems.append("\(what): expected \(expected), found \(actual)") }
        }
        let after = everySession()

        for (dp, s) in zip(live.deloadSessions, created) {
            let tag = "\(isoDay(dp.date)) \(dp.dayLabel ?? "?")"
            check("\(tag) date", dp.date, s.date)
            check("\(tag) week", week, s.weekIndex)
            check("\(tag) insertedDeload", true, s.insertedDeload == true)
            check("\(tag) status", SessionStatus.planned, s.status)
            check("\(tag) item count", dp.items.count, s.items.count)
            for (ip, i) in zip(dp.items, s.items.sorted { $0.order < $1.order }) {
                let t = "\(tag) \(ip.exerciseId)"
                check("\(t) wave", deloadWaveRaw, i.waveRaw?.lowercased() ?? "")
                check("\(t) sets", ip.sets, i.targetSets)
                check("\(t) reps", [ip.repMin, ip.repMax, ip.repMin], [i.repMin ?? -1, i.repMax ?? -1, i.targetReps])
                check("\(t) RIR", [3, 4, 4], [i.targetRIRMin ?? -1, i.targetRIRMax ?? -1, i.targetRIR])
                check("\(t) load", ip.load, i.suggestedLoad)
                check("\(t) planned loads", Array(repeating: ip.load, count: ip.sets), i.plannedLoadsBySet)
                check("\(t) array sizes", [ip.sets, ip.sets, ip.sets, ip.sets, ip.sets, ip.sets],
                      [i.plannedRepsBySet.count, i.plannedRIRsBySet.count, i.actualLoads.count,
                       i.actualReps.count, i.actualRIRs.count, i.setFeedbackBySet.count])
                if let lo = i.setMin, lo > ip.sets { problems.append("\(t): setMin \(lo) above sets \(ip.sets)") }
                if let hi = i.setMax, hi < ip.sets { problems.append("\(t): setMax \(hi) below sets \(ip.sets)") }
            }
        }
        for move in live.shifted {
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") new date", move.newDate, move.session.date)
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") new week", move.newWeek, move.session.weekIndex)
        }
        // Weeks: the old set, with the inserted week added and the later ones moved up by one.
        let expectedWeeks = Set(weeksBefore.filter { $0 < week } + [week] + weeksBefore.filter { $0 >= week }.map { $0 + 1 })
        check("weeks", expectedWeeks.sorted(), Set(meso.sessions.map(\.weekIndex)).sorted())
        if let before = totalWeeksBefore { check("totalWeeks", before + 1, meso.totalWeeks ?? -1) }
        for move in live.relaid {
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") laid-out date", move.newDate, move.session.date)
        }
        // Nothing that was not a planned session at or after the insertion week was touched, but for the laid-out dates above.
        for r in restores where !live.shifted.contains(where: { $0.session === r.session }) {
            if (r.session.date != r.date && !live.relaid.contains(where: { $0.session === r.session })) || r.session.weekInMeso != r.week || r.session.programIndex != r.programIndex {
                problems.append("\(isoDay(r.date)) \(r.session.dayLabel ?? "?"): an untouched session changed")
            }
        }
        // Dates: no moved or new session shares a day with anyone else's.
        for c in shiftCollisions(live.shifted, among: after, calendar: calendar).filter({ c in !created.contains { $0 === c.occupant } }) {
            problems.append("date collision on \(isoDay(c.date)): \(c.moved.dayLabel ?? "?") vs \(c.occupant.dayLabel ?? "?")")
        }
        if renumbered {
            let indices = affected.sorted(by: ProgramOrder.numbering).compactMap(\.programIndex)
            check("programIndex contiguous in order", Array(indices.first.map { $0..<($0 + indices.count) } ?? 0..<0), indices)
        }
        // Chains: every existing result still flows to the same target, and never into a deload item.
        let insertedItems = Set(created.flatMap(\.items).map(ObjectIdentifier.init))
        let chainsAfter = chainTargets(after)
        for (idx, (b, a)) in zip(chainsBefore, chainsAfter).enumerated() {
            let src = chainSources[idx]
            if b != a {
                problems.append("carry-forward chain changed for \(src.item.exerciseId) \(isoDay(src.session.date)) \(src.session.dayLabel ?? "?")")
            } else if let a, insertedItems.contains(a) {
                problems.append("carry-forward lands on an inserted deload item for \(src.item.exerciseId)")
            }
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw InsertDeloadError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedInsertSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw InsertDeloadError.saveFailed("\(error)")
        }

        // The saved schedule moved a week, so a scheduled next block moves with it.
        if let next = MesoLifecycle.scheduledStartDate,
           let moved = calendar.date(byAdding: .day, value: 7, to: next) {
            MesoLifecycle.scheduleNextMeso(on: moved)
        }

        var summary = live.deloadSessions.map { dp in
            "SessionItemEdit: insert deload wk\(week) \(isoDay(dp.date)) \(dp.dayLabel ?? "?") "
                + dp.items.map { "\($0.exerciseId) \($0.prescription) @ \($0.load)" }.joined(separator: "; ")
        }
        summary.append("SessionItemEdit: \(live.shifted.count) sessions moved one week later")
        summary.forEach { print($0) }
        return InsertDeloadResult(deloadSessionsCreated: created.count, sessionsShifted: live.shifted.count, summary: summary)
    }
}

// MARK: - Remove an inserted deload week

/// The inverse of `insertDeloadWeek`: deletes the sessions that carry `insertedDeload == true` for one
/// week and pulls every later planned session back a week. Generated deloads (no marker) are never touched.
extension SessionItemEditService {

    enum RemoveDeloadRefusal: Equatable {
        case inactiveMeso
        case sessionInProgress
        /// The block has no inserted deload week.
        case noInsertedDeload
        /// An inserted deload session is started, logged or completed — it stays.
        case deloadStarted
        /// Something other than the inserted deload sits in that week, so removing it would merge weeks.
        case mixedWeek
        /// A session after the deload is already completed, so the weeks cannot shift back cleanly.
        case laterSessionCompleted
        /// A shifted session would land on a day another session already occupies.
        case dateCollision
    }

    enum RemoveDeloadError: Error, Equatable {
        case refused(RemoveDeloadRefusal)
        case planStale
        case verificationFailed([String])
        case saveFailed(String)
    }

    struct RemoveDeloadPlan {
        let meso: MesoBlock
        let now: Date
        /// The inserted week that goes. Nil when there is none.
        let weekIndex: Int?
        let removals: [Session]
        let shifted: [ShiftedSession]
        let collisions: [DateCollision]
        let refusal: RemoveDeloadRefusal?
        let blockEndBefore: Date?
        let blockEndAfter: Date?
        /// As in `InsertDeloadPlan`.
        var laidOut = false
        var relaid: [ShiftedSession] = []

        var isApplicable: Bool { refusal == nil && weekIndex != nil && !removals.isEmpty }
    }

    struct RemoveDeloadResult {
        let deloadSessionsRemoved: Int
        let sessionsShifted: Int
        let summary: [String]
    }

    private struct ForcedRemoveSaveFailure: Error {}

    // MARK: Plan (no writes)

    /// `week` nil = the first inserted week that can go; an explicit week must be an inserted one.
    static func planRemoveInsertedDeloadWeek(meso: MesoBlock, context: ModelContext, now: Date = Date(), week requested: Int? = nil) -> RemoveDeloadPlan {
        let calendar = Calendar.current
        let all = meso.sessions
        let blockEndBefore = all.map(\.date).max()

        func refused(_ reason: RemoveDeloadRefusal, week: Int? = nil, collisions: [DateCollision] = []) -> RemoveDeloadPlan {
            RemoveDeloadPlan(meso: meso, now: now, weekIndex: week, removals: [], shifted: [], collisions: collisions,
                             refusal: reason, blockEndBefore: blockEndBefore, blockEndAfter: blockEndBefore)
        }

        if meso.status != .active { return refused(.inactiveMeso) }
        if all.contains(where: { $0.status == .inProgress }) { return refused(.sessionInProgress) }

        let insertedWeeks = Dictionary(grouping: all.filter { $0.insertedDeload == true }, by: \.weekIndex)
        guard !insertedWeeks.isEmpty else { return refused(.noInsertedDeload) }

        // The first inserted week that can go; if none can, report why the first one cannot.
        func blocker(_ week: Int) -> RemoveDeloadRefusal? {
            let inserted = insertedWeeks[week] ?? []
            if inserted.contains(where: { !SessionEditSafety.isSafeToModify($0) }) { return .deloadStarted }
            if all.contains(where: { $0.weekIndex == week && $0.insertedDeload != true }) { return .mixedWeek }
            if all.contains(where: { $0.weekIndex > week && $0.status != .planned }) { return .laterSessionCompleted }
            return nil
        }
        let weeks = insertedWeeks.keys.sorted()
        let chosen: Int
        if let requested {
            guard insertedWeeks[requested] != nil else { return refused(.noInsertedDeload, week: requested) }
            if let reason = blocker(requested) { return refused(reason, week: requested) }
            chosen = requested
        } else if let first = weeks.first(where: { blocker($0) == nil }) {
            chosen = first
        } else {
            return refused(blocker(weeks[0]) ?? .deloadStarted, week: weeks[0])
        }
        let week = chosen

        let removals = (insertedWeeks[week] ?? []).sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
        let moving = all.filter { $0.weekIndex > week }
            .sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
        var back = 7
        if meso.style == .flexible, let first = removals.first, let next = moving.first,
           let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: first.date), to: calendar.startOfDay(for: next.date)).day, days > 0 {
            back = days
        }
        let shifted: [ShiftedSession] = moving.map { s in
            ShiftedSession(session: s, oldDate: s.date,
                           newDate: calendar.date(byAdding: .day, value: -back, to: s.date) ?? s.date,
                           oldWeek: s.weekIndex, newWeek: s.weekIndex - 1)
        }

        let removedIDs = Set(removals.map(\.persistentModelID))
        let remaining = ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { !removedIDs.contains($0.persistentModelID) }
        let survivors = all.filter { !removedIDs.contains($0.persistentModelID) }
        let stored = survivors.map { s -> BlockReschedule.Slot in
            let slot = BlockReschedule.Slot(s)
            if let move = shifted.first(where: { $0.session === s }) { slot.date = move.newDate; slot.weekIndex = move.newWeek }
            return slot
        }
        var moved = shifted, relaid: [ShiftedSession] = []
        let laid = BlockReschedule.relaid(stored, of: meso, gone: removals, context: context, now: now)
        if let laid {
            func date(of s: Session) -> Date? { stored.first { $0.session === s }.flatMap { laid[ObjectIdentifier($0)] } }
            moved = shifted.map { ShiftedSession(session: $0.session, oldDate: $0.oldDate, newDate: date(of: $0.session) ?? $0.newDate, oldWeek: $0.oldWeek, newWeek: $0.newWeek) }
            relaid = survivors.filter { s in !shifted.contains { $0.session === s } }.sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
                .compactMap { s in
                    guard let new = date(of: s), new != s.date else { return nil }
                    return ShiftedSession(session: s, oldDate: s.date, newDate: new, oldWeek: s.weekIndex, newWeek: s.weekIndex)
                }
        }
        let collisions = shiftCollisions(moved + relaid, among: remaining, calendar: calendar)
        if !collisions.isEmpty { return refused(.dateCollision, week: week, collisions: collisions) }

        let newDates = Dictionary((moved + relaid).map { ($0.session.persistentModelID, $0.newDate) }, uniquingKeysWith: { first, _ in first })
        let blockEndAfter = survivors.map { newDates[$0.persistentModelID] ?? $0.date }.max()
        return RemoveDeloadPlan(meso: meso, now: now, weekIndex: week, removals: removals, shifted: moved,
                                collisions: [], refusal: nil, blockEndBefore: blockEndBefore, blockEndAfter: blockEndAfter,
                                laidOut: laid != nil, relaid: relaid)
    }

    // MARK: Apply

    @discardableResult
    static func removeInsertedDeloadWeek(_ plan: RemoveDeloadPlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> RemoveDeloadResult {
        guard plan.isApplicable, plan.weekIndex != nil else {
            throw RemoveDeloadError.refused(plan.refusal ?? .noInsertedDeload)
        }
        let meso = plan.meso

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        let live = planRemoveInsertedDeloadWeek(meso: meso, context: context, now: plan.now, week: plan.weekIndex)
        guard live.isApplicable, let week = live.weekIndex else {
            throw RemoveDeloadError.refused(live.refusal ?? .noInsertedDeload)
        }
        guard week == plan.weekIndex,
              live.removals.map({ $0.persistentModelID }) == plan.removals.map({ $0.persistentModelID }),
              live.shifted.map({ $0.session.persistentModelID }) == plan.shifted.map({ $0.session.persistentModelID }),
              !live.laidOut || (live.shifted.map(\.newDate) == plan.shifted.map(\.newDate)
                                && live.relaid.map(\.session.persistentModelID) == plan.relaid.map(\.session.persistentModelID)
                                && live.relaid.map(\.newDate) == plan.relaid.map(\.newDate))
        else { throw RemoveDeloadError.planStale }

        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let calendar = Calendar.current
        let removedIDs = Set(live.removals.map(\.persistentModelID))

        func survivingSessions() -> [Session] {
            var seen = Set<PersistentIdentifier>()
            return (((try? context.fetch(FetchDescriptor<Session>())) ?? []) + meso.sessions)
                .filter { !removedIDs.contains($0.persistentModelID) && seen.insert($0.persistentModelID).inserted }
        }
        let chainSources: [(session: Session, item: SessionItem)] =
            meso.sessions.sorted { $0.date < $1.date }.filter { !removedIDs.contains($0.persistentModelID) }
                .flatMap { s in s.items.filter { $0.waveRaw?.lowercased() != deloadWaveRaw }.map { (s, $0) } }
        func chainTargets(_ sessions: [Session]) -> [ObjectIdentifier?] {
            chainSources.map { PlanMemoryEngine.nextTargetItem(for: $0.item, after: $0.session, in: sessions).map(ObjectIdentifier.init) }
        }
        let chainsBefore = chainTargets(survivingSessions())
        let weeksBefore = Set(meso.sessions.map(\.weekIndex))
        let insertedBefore = meso.sessions.filter { $0.insertedDeload == true }.count

        struct SessionRestore {
            let session: Session; let date: Date; let plannedDate: Date?; let week: Int?; let programIndex: Int?
            init(_ s: Session) { session = s; date = s.date; plannedDate = s.plannedDate; week = s.weekInMeso; programIndex = s.programIndex }
        }
        let untouched = meso.sessions.filter { s in
            !removedIDs.contains(s.persistentModelID) && !live.shifted.contains { $0.session === s }
        }
        let restores = (untouched + live.shifted.map(\.session)).map(SessionRestore.init)
        let totalWeeksBefore = meso.totalWeeks
        let mesoSessionsBefore = meso.sessions
        func abandon() {
            for r in restores { r.session.date = r.date; r.session.plannedDate = r.plannedDate; r.session.weekInMeso = r.week; r.session.programIndex = r.programIndex }
            meso.totalWeeks = totalWeeksBefore
            meso.sessions = mesoSessionsBefore
            context.rollback()
        }

        // programIndex base: the lowest index in the removed + moved block, taken before anything moves.
        let base = (live.removals + live.shifted.map(\.session)).compactMap(\.programIndex).min()
        let canRenumber = live.shifted.allSatisfy { $0.session.programIndex != nil }

        // 1. Delete the inserted sessions.
        meso.sessions.removeAll { removedIDs.contains($0.persistentModelID) }
        for s in live.removals { context.delete(s) }

        // 2. Later sessions come back a week.
        for move in live.shifted {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }   // unknown stays unknown
            move.session.weekInMeso = move.newWeek
        }
        if let total = totalWeeksBefore { meso.totalWeeks = max(1, total - 1) }
        for move in live.relaid {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }
        }

        // 3. programIndex follows date order across the moved sessions (a Flexible block: its own program order).
        var renumbered = false
        if let base, canRenumber {
            let order = live.shifted.map(\.session).sorted(by: ProgramOrder.numbering)
            for (offset, s) in order.enumerated() { s.programIndex = base + offset }
            renumbered = true
        }

        // 4. Verify before anything is saved.
        var problems: [String] = []
        func check<T: Equatable>(_ what: String, _ expected: T, _ actual: T) {
            if expected != actual { problems.append("\(what): expected \(expected), found \(actual)") }
        }
        let after = survivingSessions()

        check("inserted sessions left in the block", 0, meso.sessions.filter { removedIDs.contains($0.persistentModelID) }.count)
        check("inserted sessions remaining", insertedBefore - live.removals.count, meso.sessions.filter { $0.insertedDeload == true }.count)
        for move in live.shifted {
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") new date", move.newDate, move.session.date)
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") new week", move.newWeek, move.session.weekIndex)
        }
        let expectedWeeks = Set(weeksBefore.filter { $0 < week } + weeksBefore.filter { $0 > week }.map { $0 - 1 })
        check("weeks", expectedWeeks.sorted(), Set(meso.sessions.map(\.weekIndex)).sorted())
        if let before = totalWeeksBefore { check("totalWeeks", max(1, before - 1), meso.totalWeeks ?? -1) }
        for move in live.relaid {
            check("\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?") laid-out date", move.newDate, move.session.date)
        }
        for r in restores where !live.shifted.contains(where: { $0.session === r.session }) {
            if (r.session.date != r.date && !live.relaid.contains(where: { $0.session === r.session }))
                || r.session.weekInMeso != r.week || r.session.programIndex != r.programIndex {
                problems.append("\(isoDay(r.date)) \(r.session.dayLabel ?? "?"): an untouched session changed")
            }
        }
        for c in shiftCollisions(live.shifted + live.relaid, among: after, calendar: calendar) {
            problems.append("date collision on \(isoDay(c.date)): \(c.moved.dayLabel ?? "?") vs \(c.occupant.dayLabel ?? "?")")
        }
        if renumbered {
            let indices = live.shifted.map(\.session).sorted(by: ProgramOrder.numbering).compactMap(\.programIndex)
            check("programIndex contiguous in order", Array(indices.first.map { $0..<($0 + indices.count) } ?? 0..<0), indices)
        }
        for (idx, (b, a)) in zip(chainsBefore, chainTargets(after)).enumerated() where b != a {
            let src = chainSources[idx]
            problems.append("carry-forward chain changed for \(src.item.exerciseId) \(isoDay(src.session.date)) \(src.session.dayLabel ?? "?")")
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw RemoveDeloadError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedRemoveSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw RemoveDeloadError.saveFailed("\(error)")
        }
        pruneSkipRecords(in: context)

        if let next = MesoLifecycle.scheduledStartDate,
           let moved = calendar.date(byAdding: .day, value: -7, to: next) {
            MesoLifecycle.scheduleNextMeso(on: moved)
        }

        var summary = live.removals.map { "SessionItemEdit: removed inserted deload wk\(week) \(isoDay($0.date)) \($0.dayLabel ?? "?")" }
        summary.append("SessionItemEdit: \(live.shifted.count) sessions moved one week earlier")
        summary.forEach { print($0) }
        return RemoveDeloadResult(deloadSessionsRemoved: live.removals.count, sessionsShifted: live.shifted.count, summary: summary)
    }
}

// MARK: - Place a session on a day (Rest today and the overdue Move share this one rule)

/// "Put this planned session on that day, sliding the days after it." The session goes to the chosen day. If that day holds a
/// planned, safe session of the SAME block, that session goes one day later, and so on, until a session lands on a day with no session
/// in any block or status. That day absorbs the slide and nothing after it changes (so a session never gains a neighbour, and no two
/// sessions share a day). A chain day that holds anything that cannot move refuses the whole thing and writes nothing.
///
/// Rest today is "place today's planned session on tomorrow"; the overdue card's Move is "place the missed session on the chosen day".
/// Only dates change (`date`, and `plannedDate` when it was set): `weekInMeso` and `programIndex` stay, so a slid session keeps its
/// week, its W#D# label and its place in every carry-forward chain. Same shape as the other edits: a pure plan for the preview, then
/// an apply that re-plans, writes, verifies and saves once (restoring every date on failure).
extension SessionItemEditService {

    /// Why a day in the slide cannot move out of the way.
    enum SlideBlockKind: Equatable {
        case completed, inProgress, loggedData, otherBlock, sharedDay
    }

    enum SlideRefusal: Equatable {
        /// Not a planned session that can be placed (an overdue one that is already done, skipped, started, or not past).
        case notPlaceable
        /// Rest today only: the block has no planned session today.
        case nothingToMove
        /// A session in the block is being trained.
        case sessionInProgress
        /// The chosen day is before today.
        case targetInPast
        /// The session being placed already has logged work.
        case unsafeSession
        /// A day in the chain holds something that cannot move; `occupant` is its day name.
        case blocked(day: Date, occupant: String, kind: SlideBlockKind)
    }

    enum SlideWarning: Equatable {
        /// A moved session reaches or passes the scheduled start of the next block.
        case pastNextMesoStart(date: Date, nextStart: Date)
    }

    enum SlideError: Error, Equatable {
        case refused(SlideRefusal)
        case planStale
        case verificationFailed([String])
        case saveFailed(String)
    }

    struct SlidePlan {
        let session: Session?
        let meso: MesoBlock?
        let now: Date
        /// The chosen day (start of day).
        let targetDay: Date
        /// The placed session first, then each session it pushes, in date order.
        let moves: [ShiftedSession]
        /// The latest session date of the block before and after (nil when refused).
        let blockEndBefore: Date?
        let blockEndAfter: Date?
        let warnings: [SlideWarning]
        let refusal: SlideRefusal?
        /// A Flexible block: every unstarted session is laid out again, so a move is not "one day later".
        var relaid = false

        var isApplicable: Bool { refusal == nil && !moves.isEmpty }
        /// The sessions pushed out of the way (everything but the placed one).
        var pushed: [ShiftedSession] { Array(moves.dropFirst()) }
        /// True when the last session of the block moves, so the block ends on a later day.
        var blockEndMoves: Bool { blockEndBefore != nil && blockEndAfter != nil && blockEndBefore != blockEndAfter }
    }

    struct SlideResult {
        let sessionsMoved: Int
        let summary: [String]
    }

    private struct ForcedSlideSaveFailure: Error {}

    // MARK: Plan (no writes)

    /// The one slide rule. `target` is a day (any time on it). Refuses without writing when the chain meets something that cannot move.
    /// In a Flexible block with a stored rest pattern nothing slides: every unstarted program session is laid out again, from `target` when
    /// the moving session is one of them (`BlockReschedule.planRestore`).
    static func planSlide(_ session: Session, on target: Date, context: ModelContext, now: Date = Date()) -> SlidePlan {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let targetDay = calendar.startOfDay(for: target)
        func plan(moves: [ShiftedSession] = [], before: Date? = nil, after: Date? = nil,
                  warnings: [SlideWarning] = [], refusal: SlideRefusal?, relaid: Bool = false) -> SlidePlan {
            SlidePlan(session: session, meso: session.meso, now: now, targetDay: targetDay, moves: moves,
                      blockEndBefore: before, blockEndAfter: after, warnings: warnings, refusal: refusal, relaid: relaid)
        }
        guard let meso = session.meso, session.status == .planned else { return plan(refusal: .notPlaceable) }
        if meso.sessions.contains(where: { $0.status == .inProgress }) { return plan(refusal: .sessionInProgress) }
        guard targetDay >= today else { return plan(refusal: .targetInPast) }
        guard SessionEditSafety.isSafeToModify(session) else { return plan(refusal: .unsafeSession) }

        // Every other session, any block and any status. A skipped one takes no day: nothing is trained on it, and it keeps its date.
        var seen = Set<PersistentIdentifier>()
        let others = (((try? context.fetch(FetchDescriptor<Session>())) ?? []) + meso.sessions)
            .filter { $0 !== session && $0.skippedAt == nil && seen.insert($0.persistentModelID).inserted }
        let byDay = Dictionary(grouping: others, by: { calendar.startOfDay(for: $0.date) })

        let daysToTarget = calendar.dateComponents([.day], from: calendar.startOfDay(for: session.date), to: targetDay).day ?? 0
        let newDate = calendar.date(byAdding: .day, value: daysToTarget, to: session.date) ?? targetDay
        var moves = [ShiftedSession(session: session, oldDate: session.date, newDate: newDate,
                                    oldWeek: session.weekIndex, newWeek: session.weekIndex)]

        let relay = meso.style == .flexible && BlockReschedule.storedPattern(of: meso) != nil
        func isRelaid(_ s: Session) -> Bool {
            relay && s.meso?.persistentModelID == meso.persistentModelID && s.programIndex != nil && BlockReschedule.isUnstarted(s)
        }

        var day = targetDay
        for _ in 0..<400 {
            if isRelaid(session) { moves = []; break }                       // laid out below, with the rest
            let occupants = byDay[day] ?? []
            if occupants.isEmpty { break }                                   // a free day: it absorbs the slide
            func blocked(_ kind: SlideBlockKind, _ names: String) -> SlidePlan {
                plan(refusal: .blocked(day: day, occupant: names, kind: kind))
            }
            if occupants.count > 1 { return blocked(.sharedDay, occupants.map { $0.dayLabel ?? "a session" }.joined(separator: " and ")) }
            let occupant = occupants[0]
            if isRelaid(occupant) { break }                                  // laid out again around the moved one
            let name = occupant.dayLabel ?? "a session"
            guard occupant.meso?.persistentModelID == meso.persistentModelID else { return blocked(.otherBlock, name) }
            switch occupant.status {
            case .completed: return blocked(.completed, name)
            case .inProgress: return blocked(.inProgress, name)
            case .planned: if !SessionEditSafety.isSafeToModify(occupant) { return blocked(.loggedData, name) }
            }
            moves.append(ShiftedSession(session: occupant, oldDate: occupant.date,
                                        newDate: calendar.date(byAdding: .day, value: 1, to: occupant.date) ?? occupant.date,
                                        oldWeek: occupant.weekIndex, newWeek: occupant.weekIndex))
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        }

        if relay {
            let laid = BlockReschedule.planRestore(meso, from: isRelaid(session) ? targetDay : nil,
                                                   holding: moves.map { ($0.session, $0.newDate) }, context: context, now: now)
            moves += laid.changes.map {
                ShiftedSession(session: $0.session, oldDate: $0.oldDate, newDate: $0.newDate, oldWeek: $0.session.weekIndex, newWeek: $0.session.weekIndex)
            }
            // A block waiting to start is not stepped over.
            let moving = Set(moves.map(\.session.persistentModelID))
            for m in moves {
                let d = calendar.startOfDay(for: m.newDate)
                if let held = byDay[d]?.first(where: { !moving.contains($0.persistentModelID) }) {
                    return plan(refusal: .blocked(day: d, occupant: held.dayLabel ?? "a session", kind: .otherBlock))
                }
            }
        }

        var warnings: [SlideWarning] = []
        if let next = MesoLifecycle.scheduledStartDate {
            let nextDay = calendar.startOfDay(for: next)
            for m in moves where calendar.startOfDay(for: m.newDate) >= nextDay {
                warnings.append(.pastNextMesoStart(date: m.newDate, nextStart: next))
            }
        }
        let movedTo = Dictionary(uniqueKeysWithValues: moves.map { ($0.session.persistentModelID, $0.newDate) })
        let before = meso.sessions.map(\.date).max()
        let after = meso.sessions.map { movedTo[$0.persistentModelID] ?? $0.date }.max()
        return plan(moves: moves, before: before, after: after, warnings: warnings, refusal: nil, relaid: relay)
    }

    /// Rest today: today's planned session goes to tomorrow, and the days after it slide as needed.
    static func planRestToday(meso: MesoBlock, context: ModelContext, now: Date = Date()) -> SlidePlan {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        func empty(_ r: SlideRefusal) -> SlidePlan {
            SlidePlan(session: nil, meso: meso, now: now, targetDay: tomorrow, moves: [], blockEndBefore: nil, blockEndAfter: nil, warnings: [], refusal: r)
        }
        if meso.sessions.contains(where: { $0.status == .inProgress }) { return empty(.sessionInProgress) }
        // Today's session in THIS block; sessions of any other block are never candidates.
        guard let session = meso.sessions.filter({ calendar.startOfDay(for: $0.date) == today && $0.status == .planned && $0.skippedAt == nil })
            .min(by: { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) })
        else { return empty(.nothingToMove) }
        return planSlide(session, on: tomorrow, context: context, now: now)
    }

    // MARK: Apply

    @discardableResult
    static func applySlide(_ plan: SlidePlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> SlideResult {
        guard plan.isApplicable, let meso = plan.session?.meso, let placed = plan.session else {
            throw SlideError.refused(plan.refusal ?? .notPlaceable)
        }
        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        let live = planSlide(placed, on: plan.targetDay, context: context, now: plan.now)
        guard live.isApplicable else { throw SlideError.refused(live.refusal ?? .notPlaceable) }
        guard live.moves.map({ $0.session.persistentModelID }) == plan.moves.map({ $0.session.persistentModelID }),
              live.moves.map(\.newDate) == plan.moves.map(\.newDate)
        else { throw SlideError.planStale }

        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let calendar = Calendar.current
        func everySession() -> [Session] {
            var seen = Set<PersistentIdentifier>()
            return (((try? context.fetch(FetchDescriptor<Session>())) ?? []) + meso.sessions)
                .filter { seen.insert($0.persistentModelID).inserted }
        }
        let chainSources: [(session: Session, item: SessionItem)] =
            meso.sessions.sorted { $0.date < $1.date }.flatMap { s in s.items.map { (s, $0) } }
        func chainTargets() -> [PersistentIdentifier?] {
            let sessions = everySession()
            return chainSources.map { PlanMemoryEngine.nextTargetItem(for: $0.item, after: $0.session, in: sessions)?.persistentModelID }
        }
        // As in `BlockReschedule.apply`: a re-layout that puts sessions back into program order is allowed to change the chains.
        let ahead = BlockReschedule.program(of: meso).filter(BlockReschedule.isUnstarted)
        let comparesChains = !live.relaid || zip(ahead, ahead.dropFirst()).allSatisfy { $0.date <= $1.date }
        let chainsBefore = comparesChains ? chainTargets() : []

        struct DateRestore {
            let session: Session; let date: Date; let plannedDate: Date?; let week: Int?; let programIndex: Int?
            init(_ s: Session) { session = s; date = s.date; plannedDate = s.plannedDate; week = s.weekInMeso; programIndex = s.programIndex }
        }
        let restores = live.moves.map { DateRestore($0.session) }
        func abandon() {
            for r in restores { r.session.date = r.date; r.session.plannedDate = r.plannedDate; r.session.weekInMeso = r.week; r.session.programIndex = r.programIndex }
            context.rollback()
        }

        for move in live.moves {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }   // unknown stays unknown
        }

        var problems: [String] = []
        for (idx, (move, r)) in zip(live.moves, restores).enumerated() {
            let tag = "\(isoDay(move.oldDate)) \(move.session.dayLabel ?? "?")"
            if move.session.date != move.newDate { problems.append("\(tag): date is not the planned one") }
            if idx > 0, !(live.relaid && move.session.programIndex != nil), calendar.dateComponents([.day], from: calendar.startOfDay(for: r.date), to: calendar.startOfDay(for: move.session.date)).day != 1 {
                problems.append("\(tag): did not move exactly one day")
            }
            if move.session.weekInMeso != r.week || move.session.programIndex != r.programIndex {
                problems.append("\(tag): week or index changed")
            }
        }
        let placedDay = calendar.startOfDay(for: placed.date)
        if live.relaid ? placedDay < live.targetDay : placedDay != live.targetDay { problems.append("the session is not on the chosen day") }
        let afterAll = everySession().filter { $0.skippedAt == nil }
        let perDay = Dictionary(grouping: afterAll, by: { calendar.startOfDay(for: $0.date) })
        for move in live.moves {
            let d = calendar.startOfDay(for: move.session.date)
            if (perDay[d] ?? []).count != 1 { problems.append("two sessions on \(isoDay(d))") }
        }
        for (idx, (b, a)) in zip(chainsBefore, comparesChains ? chainTargets() : []).enumerated() where b != a {
            let src = chainSources[idx]
            problems.append("carry-forward chain changed for \(src.item.exerciseId) \(isoDay(src.session.date)) \(src.session.dayLabel ?? "?")")
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw SlideError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedSlideSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw SlideError.saveFailed("\(error)")
        }

        let summary = live.moves.map {
            "SessionItemEdit: slide \($0.session.dayLabel ?? "?") \(isoDay($0.oldDate)) -> \(isoDay($0.newDate))"
        }
        summary.forEach { print($0) }
        return SlideResult(sessionsMoved: live.moves.count, summary: summary)
    }
}

// MARK: - Lower remaining planned loads to a max

/// A max load was set or lowered: every remaining planned, safe item of that exercise in the active meso whose
/// suggested or per-set load (back-off and top slots) is above it is set to the max. Same shape as the other edits:
/// a pure `planClampToMax` for the preview, then `applyClampToMax`, which re-plans against live state, writes,
/// verifies, and saves once (or restores every field and throws).
///
/// A hand-edited plan (`planEdited`) IS included: the lifter's own number above their own max is still above it. It
/// is marked "(edited by you)" in the preview, and `planEdited` stays exactly as it was. Never touched: completed or
/// in-progress sessions, a planned session with anything logged, fixed-load and bodyweight exercises (a max does not
/// apply to them), and any load already at or below the max.
extension SessionItemEditService {

    struct MaxLoadTarget {
        let session: Session
        let item: SessionItem
        let date: Date
        let weekIndex: Int
        let waveRaw: String?
        let beforeSuggested: Double
        let beforeLoads: [Double]
        /// Row indices (into the per-set arrays) that are above the max.
        let slotsAbove: [Int]
        let suggestedAbove: Bool
        let hasTop: Bool
        /// The lifter hand-edited this plan (`planEdited`); its loads are lowered all the same.
        let edited: Bool

        /// "suggested 320 -> 315, top 335 -> 315" style detail for the preview list.
        func detail(max: Double, unit: LoadUnit = .lb) -> String {
            func n(_ v: Double) -> String { LoadFormatter(unit: unit).compact(v) }
            var parts: [String] = []
            if suggestedAbove { parts.append("load \(n(beforeSuggested)) -> \(n(max))") }
            let topRows = Set(item.topRowIndices)
            let top = slotsAbove.filter { topRows.contains($0) }
            let backOffs = slotsAbove.filter { !topRows.contains($0) }
            if !backOffs.isEmpty && !suggestedAbove {
                parts.append("sets \(backOffs.map { n(beforeLoads[$0]) }.joined(separator: ", ")) -> \(n(max))")
            }
            if let t = top.first { parts.append("top \(n(beforeLoads[t])) -> \(n(max))") }
            if edited { parts.append("(edited by you)") }
            return parts.joined(separator: ", ")
        }
    }

    struct MaxLoadPlan {
        let meso: MesoBlock?
        let exerciseId: String          // canonical
        let max: Double
        let now: Date
        let targets: [MaxLoadTarget]

        var isApplicable: Bool { !targets.isEmpty }
    }

    /// The active (non-maintenance first) block, or nil when none is active.
    static func activeMeso(in context: ModelContext) -> MesoBlock? {
        let blocks = ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []).filter { $0.status == .active }
        return blocks.first { !$0.isMaintenance } ?? blocks.first
    }

    /// Plan (no writes). `meso` nil means no active block: nothing to do.
    static func planClampToMax(
        meso: MesoBlock?,
        exerciseId: String,
        max: Double,
        now: Date = Date()
    ) -> MaxLoadPlan {
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        func empty() -> MaxLoadPlan { MaxLoadPlan(meso: meso, exerciseId: canonical, max: max, now: now, targets: []) }
        guard let meso, meso.status == .active, max > 0 else { return empty() }
        let startOfToday = Calendar.current.startOfDay(for: now)
        var targets: [MaxLoadTarget] = []
        for session in meso.sessions.sorted(by: { $0.date < $1.date }) {
            guard session.status == .planned, StillAhead.holds(session, byDate: session.date >= startOfToday),
                  SessionEditSafety.isSafeToModify(session) else { continue }
            for item in session.items where ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) == canonical {
                let slots = item.plannedLoadsBySet.indices.filter { item.plannedLoadsBySet[$0] > max }
                let suggestedAbove = item.suggestedLoad > max
                guard !slots.isEmpty || suggestedAbove else { continue }
                targets.append(MaxLoadTarget(
                    session: session, item: item, date: session.date, weekIndex: session.weekIndex, waveRaw: item.waveRaw,
                    beforeSuggested: item.suggestedLoad, beforeLoads: item.plannedLoadsBySet,
                    slotsAbove: slots, suggestedAbove: suggestedAbove, hasTop: item.hasTopSet,
                    edited: item.planEdited
                ))
            }
        }
        return MaxLoadPlan(meso: meso, exerciseId: canonical, max: max, now: now, targets: targets)
    }

    /// "3 planned sessions above 315 will be set to 315"
    static func clampPreviewText(count: Int, max: Double, unit: LoadUnit = .lb) -> String {
        let n = LoadFormatter(unit: unit).compact(max)
        return "\(count) planned session\(count == 1 ? "" : "s") above \(n) will be set to \(n)"
    }

    @discardableResult
    static func applyClampToMax(_ plan: MaxLoadPlan, in context: ModelContext, hooks: ApplyHooks = ApplyHooks()) throws -> ApplyResult {
        guard plan.isApplicable else { throw ReplaceError.nothingToReplace }

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        // The plan is a preview; trust only live state.
        let live = planClampToMax(meso: plan.meso, exerciseId: plan.exerciseId, max: plan.max, now: plan.now)
        let plannedIDs = plan.targets.map { $0.item.persistentModelID }
        let liveIDs = live.targets.map { $0.item.persistentModelID }
        guard plannedIDs == liveIDs else {
            throw ReplaceError.planStale(planned: plannedIDs.count, live: liveIDs.count)
        }

        if context.hasChanges {
            print("SessionItemEdit: context had pending changes; saved them before applying so a rollback stays exact")
            try context.save()
        }

        let restorePoints = live.targets.map { ItemRestorePoint($0.item) }
        func abandon() {
            for point in restorePoints { point.restore() }
            context.rollback()
        }

        var summary: [String] = []
        for target in live.targets {
            let item = target.item
            if item.suggestedLoad > plan.max { item.suggestedLoad = plan.max }
            item.plannedLoadsBySet = item.plannedLoadsBySet.map { Swift.min($0, plan.max) }
            // planEdited is left alone (verified below): lowering to the max neither sets nor clears it.
            let line = "SessionItemEdit: \(isoDay(target.date)) \(target.session.dayLabel ?? "?") wk\(target.weekIndex) "
                + "wave=\(target.waveRaw ?? "-") \(plan.exerciseId) \(target.detail(max: plan.max, unit: (try? context.fetch(FetchDescriptor<UserProfile>()).first)?.loadUnit ?? .lb))"
            summary.append(line)
            print(line)
        }

        var problems: [String] = []
        for (target, point) in zip(live.targets, restorePoints) {
            let i = target.item
            func check<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
                if expected != actual { problems.append("\(i.exerciseId) wk\(target.weekIndex): \(name): expected \(expected), found \(actual)") }
            }
            check("suggestedLoad", Swift.min(point.suggestedLoad, plan.max), i.suggestedLoad)
            check("plannedLoads", point.plannedLoads.map { Swift.min($0, plan.max) }, i.plannedLoadsBySet)
            if i.suggestedLoad > plan.max || i.plannedLoadsBySet.contains(where: { $0 > plan.max }) {
                problems.append("\(i.exerciseId) wk\(target.weekIndex): a load is still above the max")
            }
            // Nothing else about the item moved.
            check("planEdited", point.planEdited, i.planEdited)
            check("actualLoads", point.actualLoads, i.actualLoads); check("actualReps", point.actualReps, i.actualReps)
            check("actualRIRs", point.actualRIRs, i.actualRIRs); check("isCompleted", point.isCompleted, i.isCompleted)
            check("targetSets", point.targetSets, i.targetSets); check("prescribedSets", point.prescribedSets, i.prescribedSets)
            check("plannedReps", point.plannedReps, i.plannedRepsBySet); check("plannedRIRs", point.plannedRIRs, i.plannedRIRsBySet)
            check("roles", point.roles, i.setRolesBySet); check("exerciseId", point.exerciseId, i.exerciseId)
            check("session status", SessionStatus.planned, target.session.status)
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw ReplaceError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw ReplaceError.saveFailed("\(error)")
        }
        return ApplyResult(sessionsChanged: live.targets.count, summary: summary)
    }
}

// MARK: - Round planned loads to the lifter's unit steps (after a unit switch)

extension SessionItemEditService {

    struct RoundTarget {
        let session: Session
        let item: SessionItem
        let date: Date
        let weekIndex: Int
        let waveRaw: String?
        let beforeSuggested: Double
        let beforeLoads: [Double]
        let afterSuggested: Double
        let afterLoads: [Double]
        /// Loads (suggested + per-set) whose value moves.
        let changedLoads: Int
    }

    struct RoundPlan {
        let meso: MesoBlock?
        let unit: LoadUnit
        /// In `unit`.
        let increment: Double
        let now: Date
        let targets: [RoundTarget]

        var isApplicable: Bool { !targets.isEmpty }
        /// Distinct loads that move (the "N" of "Round N planned loads").
        var loadCount: Int { targets.reduce(0) { $0 + $1.changedLoads } }
        /// Upcoming sessions that hold at least one of them (the "M" of "across M upcoming sessions").
        var sessionCount: Int { Set(targets.map { $0.session.persistentModelID }).count }
    }

    /// "Round 18 planned loads to kg steps — across 6 upcoming sessions." (the confirm title).
    static func roundPreviewTitle(_ plan: RoundPlan) -> String {
        "Round \(plan.loadCount) planned load\(plan.loadCount == 1 ? "" : "s") to \(plan.unit.label) steps"
            + " — across \(plan.sessionCount) upcoming session\(plan.sessionCount == 1 ? "" : "s")."
    }

    /// "To the nearest 1.25 kg. Completed and started sessions are not touched."
    static func roundPreviewDetail(_ plan: RoundPlan) -> String {
        "To the nearest \(LoadFormatter(unit: plan.unit).textInUnit(plan.increment)). Completed and started sessions are not touched."
    }

    /// The round offer to show now, or nil. It is open from a unit switch until answered: Round (which leaves nothing
    /// off-step) or Keep as is (`dismissRoundOffer`). An offer with nothing left to round closes itself. A lifter who
    /// never switched has no open offer, so loads that are simply typed off-step never prompt.
    static func pendingRoundOffer(profile: UserProfile, in context: ModelContext, now: Date = Date()) -> RoundPlan? {
        guard profile.roundOfferPending == true else { return nil }
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let plan = planRoundToUnit(meso: activeMeso(in: context), unit: profile.loadUnit,
                                   increment: profile.minLoadIncrement, profile: profile, customExercises: custom, now: now)
        if plan.isApplicable { return plan }
        profile.roundOfferPending = nil
        try? context.save()
        return nil
    }

    /// "Keep as is": the offer stays closed until the next unit switch.
    static func dismissRoundOffer(profile: UserProfile, in context: ModelContext) {
        profile.roundOfferPending = nil
        try? context.save()
    }

    /// The load after rounding: nearest `increment` in `unit`, never above the exercise's max load. Zero (bodyweight,
    /// unset) stays zero.
    private static func roundedForUnit(_ load: Double, item: SessionItem, plan unit: LoadUnit, increment: Double,
                                       profile: UserProfile?, custom: [CustomExercise]) -> Double {
        guard load > 0 else { return load }
        let rounded = UnitAwareRounding.round(load, increment: increment, unit: unit, mode: .nearest,
                                              base: UserProfile.loadBase(for: item.exerciseId, profile: profile))
        return UserProfile.clampedLoad(rounded, exerciseId: item.exerciseId, profile: profile, customExercises: custom)
    }

    /// Plan (no writes): the active block's planned, untouched sessions still ahead (`StillAhead`). Fixed-load lifts keep the
    /// load the lifter set. `meso` nil: nothing to do.
    static func planRoundToUnit(
        meso: MesoBlock?, unit: LoadUnit, increment: Double, profile: UserProfile?,
        customExercises: [CustomExercise] = [], now: Date = Date()
    ) -> RoundPlan {
        func empty() -> RoundPlan { RoundPlan(meso: meso, unit: unit, increment: increment, now: now, targets: []) }
        guard let meso, meso.status == .active, increment > 0 else { return empty() }
        let startOfToday = Calendar.current.startOfDay(for: now)
        var targets: [RoundTarget] = []
        for session in meso.sessions.sorted(by: { $0.date < $1.date }) {
            guard session.status == .planned, StillAhead.holds(session, byDate: session.date >= startOfToday),
                  SessionEditSafety.isSafeToModify(session) else { continue }
            for item in session.items {
                if UserProfile.isProgressionExempt(exerciseId: item.exerciseId, profile: profile) { continue }
                if ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises) { continue }
                func r(_ v: Double) -> Double {
                    roundedForUnit(v, item: item, plan: unit, increment: increment, profile: profile, custom: customExercises)
                }
                let afterSuggested = r(item.suggestedLoad)
                let afterLoads = item.plannedLoadsBySet.map(r)
                var changed = 0
                if abs(afterSuggested - item.suggestedLoad) > 1e-9 { changed += 1 }
                for (a, b) in zip(afterLoads, item.plannedLoadsBySet) where abs(a - b) > 1e-9 { changed += 1 }
                guard changed > 0 else { continue }
                targets.append(RoundTarget(
                    session: session, item: item, date: session.date, weekIndex: session.weekIndex, waveRaw: item.waveRaw,
                    beforeSuggested: item.suggestedLoad, beforeLoads: item.plannedLoadsBySet,
                    afterSuggested: afterSuggested, afterLoads: afterLoads, changedLoads: changed
                ))
            }
        }
        return RoundPlan(meso: meso, unit: unit, increment: increment, now: now, targets: targets)
    }

    /// Applies the plan to live state only; verifies each item (loads are the rounded ones, planEdited and everything
    /// else untouched) and restores everything on any problem.
    @discardableResult
    static func applyRoundToUnit(
        _ plan: RoundPlan, profile: UserProfile?, customExercises: [CustomExercise] = [],
        in context: ModelContext, hooks: ApplyHooks = ApplyHooks()
    ) throws -> ApplyResult {
        guard plan.isApplicable else { throw ReplaceError.nothingToReplace }

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        let live = planRoundToUnit(meso: plan.meso, unit: plan.unit, increment: plan.increment, profile: profile,
                                   customExercises: customExercises, now: plan.now)
        let plannedIDs = plan.targets.map { $0.item.persistentModelID }
        let liveIDs = live.targets.map { $0.item.persistentModelID }
        guard plannedIDs == liveIDs else {
            throw ReplaceError.planStale(planned: plannedIDs.count, live: liveIDs.count)
        }

        if context.hasChanges { try context.save() }

        let restorePoints = live.targets.map { ItemRestorePoint($0.item) }
        func abandon() {
            for point in restorePoints { point.restore() }
            context.rollback()
        }

        var summary: [String] = []
        for target in live.targets {
            target.item.suggestedLoad = target.afterSuggested
            target.item.plannedLoadsBySet = target.afterLoads
            // planEdited is left alone (verified below): re-rounding to the unit's steps neither sets nor clears it.
            let line = "SessionItemEdit: round \(isoDay(target.date)) \(target.session.dayLabel ?? "?") wk\(target.weekIndex) "
                + "\(target.item.exerciseId) \(target.changedLoads) load(s) to \(plan.unit.label) steps"
            summary.append(line)
            print(line)
        }

        var problems: [String] = []
        for (target, point) in zip(live.targets, restorePoints) {
            let i = target.item
            func check<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
                if expected != actual { problems.append("\(i.exerciseId) wk\(target.weekIndex): \(name): expected \(expected), found \(actual)") }
            }
            check("suggestedLoad", target.afterSuggested, i.suggestedLoad)
            check("plannedLoads", target.afterLoads, i.plannedLoadsBySet)
            check("planEdited", point.planEdited, i.planEdited)
            check("actualLoads", point.actualLoads, i.actualLoads); check("actualReps", point.actualReps, i.actualReps)
            check("actualRIRs", point.actualRIRs, i.actualRIRs); check("isCompleted", point.isCompleted, i.isCompleted)
            check("targetSets", point.targetSets, i.targetSets); check("prescribedSets", point.prescribedSets, i.prescribedSets)
            check("plannedReps", point.plannedReps, i.plannedRepsBySet); check("plannedRIRs", point.plannedRIRs, i.plannedRIRsBySet)
            check("roles", point.roles, i.setRolesBySet); check("exerciseId", point.exerciseId, i.exerciseId)
            check("session status", SessionStatus.planned, target.session.status)
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }

        guard problems.isEmpty else {
            abandon()
            throw ReplaceError.verificationFailed(problems)
        }
        do {
            if hooks.forceSaveFailure { throw ForcedSaveFailure() }
            try context.save()
        } catch {
            abandon()
            throw ReplaceError.saveFailed("\(error)")
        }
        return ApplyResult(sessionsChanged: live.targets.count, summary: summary)
    }
}

// MARK: - Undo for a multi-session prescription change

extension SessionItemEditService {

    /// Exactly the fields `applyChange` can write, as they were on exactly the items it changes, captured BEFORE the
    /// apply. Undo puts these back; it is not a backup restore, so logged data, loads the lifter has typed since and
    /// every other item are never touched.
    struct PrescriptionUndo {
        struct Point {
            let item: SessionItem
            let session: Session
            let targetSets: Int, targetReps: Int, targetRIR: Int
            let setMin: Int?, setMax: Int?, repMin: Int?, repMax: Int?, rirMin: Int?, rirMax: Int?
            let plannedLoads: [Double], plannedReps: [Int], plannedRIRs: [Int]
            let roles: [String]?, topRepMin: Int?, topRepMax: Int?, topRIR: Int?
            let prescribedSets: Int?
            let notes: NoteFields

            init(_ target: PrescriptionTarget) {
                let i = target.item
                item = i; session = target.session
                targetSets = i.targetSets; targetReps = i.targetReps; targetRIR = i.targetRIR
                setMin = i.setMin; setMax = i.setMax; repMin = i.repMin; repMax = i.repMax
                rirMin = i.targetRIRMin; rirMax = i.targetRIRMax
                plannedLoads = i.plannedLoadsBySet; plannedReps = i.plannedRepsBySet; plannedRIRs = i.plannedRIRsBySet
                roles = i.setRolesBySet; topRepMin = i.topRepMin; topRepMax = i.topRepMax; topRIR = i.topRIR
                prescribedSets = i.prescribedSets
                notes = NoteFields(i)
            }

            func restore() {
                item.clearSetDraftsIfLayoutChanges(toSets: targetSets, roles: roles)
                item.targetSets = targetSets; item.targetReps = targetReps; item.targetRIR = targetRIR
                item.setMin = setMin; item.setMax = setMax; item.repMin = repMin; item.repMax = repMax
                item.targetRIRMin = rirMin; item.targetRIRMax = rirMax
                item.plannedLoadsBySet = plannedLoads; item.plannedRepsBySet = plannedReps; item.plannedRIRsBySet = plannedRIRs
                item.setRolesBySet = roles; item.topRepMin = topRepMin; item.topRepMax = topRepMax; item.topRIR = topRIR
                item.prescribedSets = prescribedSets
                notes.write(to: item)
            }
        }

        let points: [Point]
        var sessionCount: Int { points.count }
    }

    /// Call before `applyChange(plan)`.
    static func capturePrescriptionUndo(for plan: ChangePlan) -> PrescriptionUndo {
        PrescriptionUndo(points: plan.targets.map(PrescriptionUndo.Point.init))
    }

    /// Puts the captured fields back on the captured items and saves. An item that is gone, or whose session is no
    /// longer planned (started or logged since), is left alone. Returns how many sessions were restored.
    @discardableResult
    static func undoPrescriptionChange(_ undo: PrescriptionUndo, in context: ModelContext) throws -> Int {
        let usable = undo.points.filter { $0.item.modelContext != nil && !$0.item.isDeleted && $0.session.status == .planned }
        for point in usable { point.restore() }
        do { try context.save() } catch {
            context.rollback()
            throw ReplaceError.saveFailed("\(error)")
        }
        return usable.count
    }
}

// MARK: - Overdue planned sessions (the Today card and the Program tab's Missed row)

/// A planned session whose day passed without being trained (the lifter trained a different one, or none). Today and the Program tab used to
/// show nothing for it. Now it is offered three ways out: Do today, Move to a date, or Skip. Do today and Move reuse the Rest-today shape:
/// a pure plan for the preview, then an apply that re-plans, writes, verifies and saves once (restoring every date on failure). Only DATES change:
/// weeks, program order (so the W#D# label), loads, exercises and logged work stay as they are.
extension SessionItemEditService {

    /// The card on Today covers the last two days; older ones go to the Program tab's collapsed Missed row.
    static let overdueCardDays = 2

    /// Planned (not started), not skipped, nothing logged, in an active block, dated before today, and NOT superseded. Oldest first.
    ///
    /// Superseded: a session with the same day label in the same block was completed on or after this one's date (the lifter trained that day's
    /// session on another day, or a later week's one). The program already moved on; offering it again would be noise. Read-only: nothing is written,
    /// and the session stays planned in the store.
    static func overdueSessions(in sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let today = calendar.startOfDay(for: now)
        func label(_ s: Session) -> String? {
            guard let l = s.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !l.isEmpty else { return nil }
            return l
        }
        var completedDays: [PersistentIdentifier: [String: [Date]]] = [:]       // block -> label -> day of each completion
        for c in sessions where c.isPerformed {
            guard let block = c.meso?.persistentModelID, let l = label(c) else { continue }
            completedDays[block, default: [:]][l, default: []].append(calendar.startOfDay(for: c.completedAt ?? c.date))
        }
        func superseded(_ s: Session) -> Bool {
            guard let block = s.meso?.persistentModelID, let l = label(s) else { return false }
            let due = calendar.startOfDay(for: s.date)
            return completedDays[block]?[l]?.contains { $0 >= due } ?? false
        }
        return sessions.filter { s in
            s.status == .planned && s.skippedAt == nil && s.meso?.status == .active && s.meso?.isMaintenance != true
                && calendar.startOfDay(for: s.date) < today && SessionEditSafety.isSafeToModify(s) && !superseded(s)
        }.sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
    }

    /// What the Missed card and row list: the overdue sessions, none of a Flexible block, where a past date means nothing was missed.
    /// (`overdueSessions` itself still has them: "Restore rest days" lays them out again.)
    private static func shownAsMissed(_ sessions: [Session], now: Date, calendar: Calendar) -> [Session] {
        overdueSessions(in: sessions, now: now, calendar: calendar).filter { $0.meso?.style != .flexible }
    }

    /// Overdue by one or two days: the card on Today.
    static func recentlyMissed(in sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let cutoff = calendar.date(byAdding: .day, value: -overdueCardDays, to: calendar.startOfDay(for: now)) ?? now
        return shownAsMissed(sessions, now: now, calendar: calendar).filter { calendar.startOfDay(for: $0.date) >= cutoff }
    }

    /// Overdue by more than two days: the Program tab's Missed (N) row.
    static func olderMissed(in sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let cutoff = calendar.date(byAdding: .day, value: -overdueCardDays, to: calendar.startOfDay(for: now)) ?? now
        return shownAsMissed(sessions, now: now, calendar: calendar).filter { calendar.startOfDay(for: $0.date) < cutoff }
    }

    // MARK: Skip

    /// "Skip": the lifter chose not to train it. It stays planned and dated where it was, so the missed-session and fatigue signals still
    /// count it; `skippedAt` only takes it off the overdue surfaces.
    static func skip(_ session: Session, now: Date = Date(), in context: ModelContext,
                     recordDirectory: URL = skipRecordDirectory()) throws {
        guard session.status == .planned, SessionEditSafety.isSafeToModify(session) else { return }
        let firstSkip = session.skippedAt == nil
        session.skippedAt = now
        session.clearSetDrafts()
        let before = itemSnapshots(besides: session, in: context)
        handForward(session, in: context)
        try context.save()
        if firstSkip { writeSkipRecord(of: session, before: before, in: context, to: recordDirectory) }
    }

    /// The skip's own carry-forward (`PlanMemoryEngine.handForward`), saved by the caller with the skip.
    private static func handForward(_ session: Session, in context: ModelContext) {
        let all = (try? context.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))) ?? []
        PlanMemoryEngine(context: context).handForward(skipped: session, in: all)
    }

    /// "Skip session" on Today, and Finish with every set skipped one by one: the session is what Skip leaves,
    /// planned on its planned date, with `skippedAt`. The skipped rows are unlogged again, except the ones skipped for pain: those keep
    /// their mark and reason, which hold the next load (`PlaceholderRefresh`). No history row, Health link or carry-forward.
    /// Nothing happens when a set was logged or the session is completed.
    static func skipUnlogged(_ session: Session, now: Date = Date(), in context: ModelContext,
                             recordDirectory: URL = skipRecordDirectory()) throws {
        guard session.status != .completed, !session.hasLoggedSet else { return }
        let firstSkip = session.skippedAt == nil
        for item in session.items {
            let fingerprint = item.writeFingerprint()
            defer { item.stampIfChanged(since: fingerprint) }
            // The line "0 of 4 planned sets logged (4 skipped)" describes sets that are no longer marked.
            if CoachingEngine.isNothingLoggedNote(item.coachNote) { item.coachNote = nil }
            item.isCompleted = false
            for i in item.restPausePatternsBySet.indices where item.restPausePatternsBySet[i] == SessionEditSafety.skipMarker {
                if item.setFeedbackBySet.indices.contains(i) {
                    if item.setFeedbackBySet[i] == SetFeedback.pain.rawValue { continue }
                    item.setFeedbackBySet[i] = ""
                }
                item.restPausePatternsBySet[i] = ""
            }
        }
        session.status = .planned
        if session.completedAt != nil { session.date = session.plannedDate ?? session.date }     // the last skipped row had stamped the time on it
        session.completedAt = nil
        session.startedAt = nil
        session.skippedAt = now
        session.clearSetDrafts()
        let before = itemSnapshots(besides: session, in: context)
        handForward(session, in: context)
        do { try context.save() } catch { context.rollback(); throw error }
        if firstSkip { writeSkipRecord(of: session, before: before, in: context, to: recordDirectory) }
    }

    // MARK: Do today / Move

    /// "Do today" / "Move": a missed (overdue) planned session goes to the chosen day through the one slide rule (`planSlide`).
    /// Only DATES change: weeks, program order (so the W#D# label), loads, exercises and logged work stay as they are.
    static func planPlaceOverdue(_ session: Session, on target: Date, context: ModelContext, now: Date = Date()) -> SlidePlan {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let meso = session.meso, meso.status == .active, session.status == .planned, session.skippedAt == nil,
              calendar.startOfDay(for: session.date) < today else {
            return SlidePlan(session: session, meso: session.meso, now: now, targetDay: calendar.startOfDay(for: target), moves: [],
                             blockEndBefore: nil, blockEndAfter: nil, warnings: [], refusal: .notPlaceable)
        }
        return planSlide(session, on: target, context: context, now: now)
    }
}

// MARK: - "Make every week the same" (wave block -> wave-less)

/// A lifter whose program does not change its rep ranges week to week can turn an active wave block into a wave-less one. Every remaining
/// UNSTARTED session takes ONE prescription per slot (sets, reps, RIR target, top-set layout; never notes) from the week type the lifter keeps (default: the one trained
/// most recently), its wave letter is cleared, and its planned load becomes the coach decision from the most recent completed session of that
/// day for that exercise. From then on carry-forward chains by day label, as in "Use my own program". Scheduled deload items are left alone
/// (DeloadRule / the refresh still fill them). No completed or started session is touched. The plan is a dry apply that is rolled back, so the
/// preview lists exactly what apply writes; apply needs the backup the caller took first, and an undo record is kept.
extension SessionItemEditService {

    struct WeekType: Equatable {
        let letter: String
        /// The last day a session of this week type was completed (nil: never trained).
        let lastTrained: Date?
        /// Unstarted sessions of this week type that would change.
        let remaining: Int
    }

    /// Everything a conversion can change on an item, as it was or will be.
    struct SameWeekSnapshot: Codable, Equatable {
        var waveRaw: String?
        var priorityRaw: String?
        var targetSets: Int, targetReps: Int, targetRIR: Int
        var prescribedSets: Int?
        var suggestedLoad: Double
        var setMin: Int?, setMax: Int?, repMin: Int?, repMax: Int?, targetRIRMin: Int?, targetRIRMax: Int?
        var intensifierRaw: String?, intensifierNotes: String?, prescriptionNotes: String?
        var plannedRepsBySet: [Int], plannedLoadsBySet: [Double], plannedRIRsBySet: [Int]
        var setRolesBySet: [String]?
        var topRepMin: Int?, topRepMax: Int?, topRIR: Int?
        var coachNote: String?
        var loadEverWritten: Bool?
        var loadSizedAt: Date?
        var updatedAt: Date?

        init(_ i: SessionItem) {
            waveRaw = i.waveRaw; priorityRaw = i.priorityRaw
            targetSets = i.targetSets; targetReps = i.targetReps; targetRIR = i.targetRIR; prescribedSets = i.prescribedSets
            suggestedLoad = i.suggestedLoad
            setMin = i.setMin; setMax = i.setMax; repMin = i.repMin; repMax = i.repMax
            targetRIRMin = i.targetRIRMin; targetRIRMax = i.targetRIRMax
            intensifierRaw = i.intensifierRaw; intensifierNotes = i.intensifierNotes; prescriptionNotes = i.prescriptionNotes
            plannedRepsBySet = i.plannedRepsBySet; plannedLoadsBySet = i.plannedLoadsBySet; plannedRIRsBySet = i.plannedRIRsBySet
            setRolesBySet = i.setRolesBySet; topRepMin = i.topRepMin; topRepMax = i.topRepMax; topRIR = i.topRIR
            coachNote = i.coachNote; loadEverWritten = i.loadEverWritten; loadSizedAt = i.loadSizedAt; updatedAt = i.updatedAt
        }

        func restore(_ i: SessionItem) {
            i.clearSetDraftsIfLayoutChanges(toSets: targetSets, roles: setRolesBySet)
            i.waveRaw = waveRaw; i.priorityRaw = priorityRaw
            i.targetSets = targetSets; i.targetReps = targetReps; i.targetRIR = targetRIR; i.prescribedSets = prescribedSets
            i.suggestedLoad = suggestedLoad
            i.setMin = setMin; i.setMax = setMax; i.repMin = repMin; i.repMax = repMax
            i.targetRIRMin = targetRIRMin; i.targetRIRMax = targetRIRMax
            i.intensifierRaw = intensifierRaw; i.intensifierNotes = intensifierNotes; i.prescriptionNotes = prescriptionNotes
            i.plannedRepsBySet = plannedRepsBySet; i.plannedLoadsBySet = plannedLoadsBySet; i.plannedRIRsBySet = plannedRIRsBySet
            i.setRolesBySet = setRolesBySet; i.topRepMin = topRepMin; i.topRepMax = topRepMax; i.topRIR = topRIR
            i.coachNote = coachNote; i.loadEverWritten = loadEverWritten; i.loadSizedAt = loadSizedAt; i.updatedAt = updatedAt
        }
    }

    struct SameWeekChange {
        let session: Session
        let item: SessionItem
        let before: SameWeekSnapshot
        let after: SameWeekSnapshot
        /// Why a part was kept (planEdited load, no matching slot in the kept week type, top-set shape differs).
        let notes: [String]
        /// A plan the lifter edited by hand: its prescription and load are kept exactly; only the week letter goes (so its day still chains).
        var keptAsEdited: Bool = false
        var itemID: String { item.id?.uuidString ?? "\(item.persistentModelID)" }
    }

    enum SameWeekRefusal: Equatable {
        case notAWaveBlock
        case sessionInProgress
        case noUnstartedSessions
        case unknownWeekType
        /// The dry run would have changed a completed or started session (never expected: nothing is written).
        case wouldTouchHistory
        /// The converted plan failed its own check (an item neither matches its reference nor is listed as having none). Nothing is written.
        case verificationFailed([String])
    }

    /// An unstarted item the conversion cannot convert: nothing of the kept week type exists for its day and exercise, or the kept week's version has a
    /// different top-set shape. The conversion leaves it exactly as it is, week letter included, and the preview names it.
    struct SameWeekUnmatched {
        enum Reason: Equatable {
            /// No item of the kept week type exists for this day and exercise.
            case noKeptWeekVersion
            /// The kept week's version has a top set and this one doesn't (or the other way round): its prescription can't be copied.
            case topSetShapeDiffers
        }
        let session: Session
        let item: SessionItem
        let reason: Reason
        var itemID: String { item.id?.uuidString ?? "\(item.persistentModelID)" }
    }

    struct SameWeekPlan {
        let meso: MesoBlock
        let keep: String
        let changes: [SameWeekChange]
        let sessionsChanged: Int
        /// Exercises converted (not counting the ones kept as the lifter edited them).
        let itemsChanged: Int
        /// Exercises the lifter edited by hand: kept entirely (prescription and load).
        let editedKept: Int
        /// Items with no kept-week version for their day and exercise: left untouched (prescription, load and week letter).
        let unmatched: [SameWeekUnmatched]
        var unmatchedSlots: Int { unmatched.count }
        let refusal: SameWeekRefusal?
        var isApplicable: Bool { refusal == nil && !changes.isEmpty }
        var converted: [SameWeekChange] { changes.filter { !$0.keptAsEdited } }
        var keptAsEdited: [SameWeekChange] { changes.filter { $0.keptAsEdited } }
        /// The converted sessions, and the two exception lists, in the order the preview shows them (`ProgramOrder.listed`).
        var sessionsListed: [Session] { ProgramOrder.listed(converted.map(\.session)) }
        var keptAsEditedListed: [SameWeekChange] { inListOrder(keptAsEdited, \.session, \.item) }
        var unmatchedListed: [SameWeekUnmatched] { inListOrder(unmatched, \.session, \.item) }
        private func inListOrder<T>(_ rows: [T], _ session: (T) -> Session, _ item: (T) -> SessionItem) -> [T] {
            let listed = ProgramOrder.listed(rows.map(session))
            func place(_ row: T) -> (Int, Int) { (listed.firstIndex { $0 === session(row) } ?? listed.count, item(row).order) }
            return rows.sorted { place($0) < place($1) }
        }
    }

    struct SameWeekResult {
        let sessionsChanged: Int
        let itemsChanged: Int
        let undoURL: URL?
    }

    enum SameWeekError: Error, Equatable {
        case refused(SameWeekRefusal)
        case planStale
        case verificationFailed([String])
        case saveFailed(String)
    }

    private static func letter(_ i: SessionItem) -> String? {
        guard let l = i.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased(), !l.isEmpty, l != "deload" else { return nil }
        return l
    }
    private static func isDeloadItem(_ i: SessionItem) -> Bool { i.waveRaw?.lowercased() == "deload" }

    // MARK: Week types

    static func sameWeekTypes(in meso: MesoBlock) -> [WeekType] {
        var letters: [String: (last: Date?, remaining: Int)] = [:]
        for s in meso.sessions {
            let ls = Set(s.items.compactMap(letter))
            for l in ls {
                var e = letters[l] ?? (nil, 0)
                if s.status == .completed { e.last = max(e.last ?? .distantPast, s.completedAt ?? s.date) }
                if SessionEditSafety.isSafeToModify(s) { e.remaining += 1 }
                letters[l] = e
            }
        }
        return letters.map { WeekType(letter: $0.key, lastTrained: $0.value.last, remaining: $0.value.remaining) }
            .sorted { $0.letter < $1.letter }
    }

    /// The week type trained most recently; the first letter when nothing is done yet.
    static func defaultKeptWeekType(in meso: MesoBlock) -> String? {
        let types = sameWeekTypes(in: meso)
        return types.filter { $0.lastTrained != nil }.max { ($0.lastTrained ?? .distantPast) < ($1.lastTrained ?? .distantPast) }?.letter ?? types.first?.letter
    }

    // MARK: Plan (dry apply, rolled back)

    static func planSameEveryWeek(meso: MesoBlock, keep: String, context: ModelContext, now: Date = Date()) -> SameWeekPlan {
        func refused(_ r: SameWeekRefusal) -> SameWeekPlan {
            SameWeekPlan(meso: meso, keep: keep, changes: [], sessionsChanged: 0, itemsChanged: 0, editedKept: 0, unmatched: [], refusal: r)
        }
        let types = sameWeekTypes(in: meso)
        guard !types.isEmpty else { return refused(.notAWaveBlock) }
        guard types.contains(where: { $0.letter == keep.lowercased() }) else { return refused(.unknownWeekType) }
        if meso.sessions.contains(where: { $0.status == .inProgress }) { return refused(.sessionInProgress) }
        guard types.contains(where: { $0.remaining > 0 }) else { return refused(.noUnstartedSessions) }

        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }
        if context.hasChanges { try? context.save() }          // so the rollback below puts back exactly what was there

        let history = historyFingerprints(meso)
        let outcome = performSameWeek(meso: meso, keep: keep.lowercased(), context: context)
        let touched = history != historyFingerprints(meso)
        context.rollback()
        if touched { return refused(.wouldTouchHistory) }
        if !outcome.problems.isEmpty { return refused(.verificationFailed(outcome.problems)) }
        let changes = outcome.changes
        return SameWeekPlan(meso: meso, keep: keep.lowercased(), changes: changes,
                            sessionsChanged: Set(changes.filter { !$0.keptAsEdited }.map { $0.session.persistentModelID }).count,
                            itemsChanged: changes.filter { !$0.keptAsEdited }.count,
                            editedKept: changes.filter { $0.keptAsEdited }.count, unmatched: outcome.unmatched, refusal: nil)
    }

    /// Everything that must NOT change: every item of every session that is not an unstarted planned one.
    private static func historyFingerprints(_ meso: MesoBlock) -> [PersistentIdentifier: SessionItem.WriteFingerprint] {
        var out: [PersistentIdentifier: SessionItem.WriteFingerprint] = [:]
        for s in meso.sessions where !SessionEditSafety.isSafeToModify(s) {
            for i in s.items { out[i.persistentModelID] = i.writeFingerprint() }
        }
        return out
    }

    // MARK: The conversion itself (shared by plan and apply)

    /// The part of a prescription the conversion makes equal to the kept week's.
    private struct PrescriptionSig: Equatable {
        let sets: Int, repMin: Int?, repMax: Int?, reps: Int, rir: Int, rirMin: Int?, rirMax: Int?, setMin: Int?, setMax: Int?, intensifier: String?
        init(_ i: SessionItem) {
            sets = i.effectivePrescribedSets; repMin = i.repMin; repMax = i.repMax; reps = i.targetReps
            rir = i.targetRIR; rirMin = i.targetRIRMin; rirMax = i.targetRIRMax; setMin = i.setMin; setMax = i.setMax; intensifier = i.intensifierRaw
        }
    }

    private struct SameWeekOutcome { var changes: [SameWeekChange]; var unmatched: [SameWeekUnmatched]; var problems: [String] }

    /// Mutates the model (the caller rolls back for a preview, or saves for an apply).
    private static func performSameWeek(meso: MesoBlock, keep: String, context: ModelContext) -> SameWeekOutcome {
        let targets = ProgramOrder.listed(meso.sessions.filter { SessionEditSafety.isSafeToModify($0) })
        var before: [PersistentIdentifier: SameWeekSnapshot] = [:]
        let notes: [PersistentIdentifier: [String]] = [:]
        var order: [(Session, SessionItem)] = []
        for s in targets { for i in s.items where letter(i) != nil { before[i.persistentModelID] = SameWeekSnapshot(i); order.append((s, i)) } }
        var unmatched: [SameWeekUnmatched] = []

        // The reference table, built from the block exactly as it is BEFORE the first write: for each (day, exercise) the kept week type's item,
        // the most recent completed one, else the earliest planned one. Step 1 reads only this table (the lifter's items lose their week letter
        // as it goes, so a live lookup would stop finding references part-way through). An item of the kept week type is its own candidate.
        struct Reference { let dayLabel: String?; let canonical: String; let item: SessionItem; let sig: PrescriptionSig }
        var references: [Reference] = []
        var seenKeys: [(String?, String)] = []
        for s in meso.sessions {
            for i in s.items where letter(i) == keep {
                let canonical = ExerciseCatalog.canonicalExerciseId(for: i.exerciseId)
                if seenKeys.contains(where: { SessionDayLabelMatcher.matches($0.0, s.dayLabel) && $0.1 == canonical }) { continue }
                seenKeys.append((s.dayLabel, canonical))
                let cands: [(Session, SessionItem)] = meso.sessions.compactMap { o in
                    guard SessionDayLabelMatcher.matches(o.dayLabel, s.dayLabel),
                          let m = o.items.first(where: { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonical && letter($0) == keep }) else { return nil }
                    return (o, m)
                }
                let pick = cands.filter { $0.0.status == .completed }.max(by: { $0.0.date < $1.0.date })
                    ?? ProgramOrder.listed(cands.filter { $0.0.status == .planned }.map(\.0)).first.flatMap { s in cands.first { $0.0 === s } }
                if let pick { references.append(Reference(dayLabel: s.dayLabel, canonical: canonical, item: pick.1, sig: PrescriptionSig(pick.1))) }
            }
        }
        func reference(for item: SessionItem, in session: Session) -> Reference? {
            let canonical = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
            return references.first { $0.canonical == canonical && SessionDayLabelMatcher.matches($0.dayLabel, session.dayLabel) }
        }

        // 1. Prescription from the kept week type; the wave letter goes (except on an item that has no kept-week version at all).
        var expected: [PersistentIdentifier: PrescriptionSig] = [:]
        var unmatchedIDs: Set<PersistentIdentifier> = []
        for (session, item) in order {
            let key = item.persistentModelID
            if item.planEdited {
                // The lifter's own plan: prescription and load stay exactly as they are. Only the week letter goes, so the day still chains.
                item.waveRaw = nil
                continue
            }
            guard let found = reference(for: item, in: session) else {
                // No item of the kept week type exists for this day and exercise: nothing to convert it to. Untouched, letter included.
                unmatched.append(SameWeekUnmatched(session: session, item: item, reason: .noKeptWeekVersion))
                unmatchedIDs.insert(key)
                continue
            }
            let ref = found.item
            if ref.hasTopSet != item.hasTopSet {
                unmatched.append(SameWeekUnmatched(session: session, item: item, reason: .topSetShapeDiffers))
                unmatchedIDs.insert(key)
                continue
            }
            expected[key] = found.sig
            if ref !== item {
                let n = max(0, ref.effectivePrescribedSets)
                item.setPrescribedSets(n)
                item.setMin = ref.setMin; item.setMax = ref.setMax
                item.repMin = ref.repMin; item.repMax = ref.repMax; item.targetReps = ref.targetReps
                item.targetRIR = ref.targetRIR; item.targetRIRMin = ref.targetRIRMin; item.targetRIRMax = ref.targetRIRMax
                // Notes are not plan (same rule as the Change prescription note): the item keeps its own `prescriptionNotes` and `intensifierNotes`.
                item.intensifierRaw = ref.intensifierRaw; item.priorityRaw = ref.priorityRaw ?? item.priorityRaw
                if ref.hasTopSet {
                    item.plannedRepsBySet = ref.plannedRepsBySet; item.plannedRIRsBySet = ref.plannedRIRsBySet
                    item.setRoles(ref.setRolesBySet)
                    item.topRepMin = ref.topRepMin; item.topRepMax = ref.topRepMax; item.topRIR = ref.topRIR
                    item.plannedLoadsBySet = resized(item.plannedLoadsBySet, to: ref.plannedRepsBySet.count, fallback: item.suggestedLoad)
                } else {
                    let sets = max(n, 0)
                    item.plannedRepsBySet = Array(repeating: ref.targetReps, count: sets)
                    item.plannedRIRsBySet = Array(repeating: ref.targetRIR, count: sets)
                    item.plannedLoadsBySet = resized(Array(item.plannedLoadsBySet.prefix(max(item.plannedLoadsBySet.count, 1))), to: sets, fallback: item.suggestedLoad)
                }
            }
            item.waveRaw = nil
        }

        // 2. Loads: the coach decision of the most recent completed session of each day, written by the same carry-forward that runs after every
        // session. The completed session keeps its letter (it is history), so it is read as wave-less for the replay and restored right after.
        let engine = PlanMemoryEngine(context: context)
        let days = Dictionary(grouping: order.filter { !unmatchedIDs.contains($0.1.persistentModelID) }.map { $0.0 }, by: { ($0.dayLabel ?? "").trimmingCharacters(in: .whitespaces).lowercased() })
        /// What an item plans now (its suggested load, or its heaviest slot).
        func plannedLoad(_ i: SessionItem) -> Double { max(i.suggestedLoad, i.plannedLoadsBySet.max() ?? 0) }
        for (_, group) in days {
            // `order` has one entry per ITEM, so a session shows up once per exercise: one entry per session here.
            var seenSessions = Set<PersistentIdentifier>()
            let remaining = group.filter { seenSessions.insert($0.persistentModelID).inserted }
            guard let sample = remaining.first,
                  let source = meso.sessions.filter({ $0.status == .completed && SessionDayLabelMatcher.matches($0.dayLabel, sample.dayLabel) })
                    .max(by: { $0.date < $1.date }) else { continue }
            let firstRemaining = ProgramOrder.listed(remaining)
            // Loads ALREADY WRITTEN on this day's unstarted sessions before anything below runs, per exercise: the week-1 increase the
            // rotation parked on the next A week sits here. The conversion never lowers a load below it.
            func converted(_ i: SessionItem) -> Bool { i.waveRaw == nil && !isDeloadItem(i) && !i.planEdited }
            var written: [String: Double] = [:]
            for s in firstRemaining { for i in s.items where converted(i) {
                let c = ExerciseCatalog.canonicalExerciseId(for: i.exerciseId)
                written[c] = max(written[c] ?? 0, plannedLoad(i))
            } }
            let waveBackup = source.items.map { ($0, $0.waveRaw) }
            for item in source.items where item.waveRaw?.lowercased() != "deload" { item.waveRaw = nil }
            // The source is a completed session: history. No baseline is adopted into it (the targets are filled afterwards by the same
            // placeholder rule a launch runs), so the replay cannot write to it.
            engine.carryForwardPlans(from: source, adoptBaseline: false)
            for (item, wave) in waveBackup { item.waveRaw = wave }
            // The decision lands on the NEXT planned session of the day (increase: +step, hold: the same load), never below a load already
            // written on that day's sessions; every later unstarted session takes that load unless it is lower-than-written or hand-edited.
            // A skipped session takes no carried load, so the decision is read off the next one that is not.
            let first = firstRemaining.first { $0.skippedAt == nil } ?? firstRemaining[0]
            for firstItem in first.items where converted(firstItem) {
                let canonical = ExerciseCatalog.canonicalExerciseId(for: firstItem.exerciseId)
                let floor = written[canonical] ?? 0
                let top = firstItem.hasTopSet ? firstItem.topValues(firstItem.plannedLoadsBySet, fallback: 0).first : nil
                if floor > plannedLoad(firstItem) + 0.001 {
                    PlanMemoryEngine.applyPropagatedLoad(floor, top: top, to: firstItem)
                }
                let decided = max(plannedLoad(firstItem), floor)
                for later in firstRemaining where later !== first {
                    guard let dst = later.items.first(where: { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonical }),
                          converted(dst), plannedLoad(dst) + 0.001 < decided else { continue }
                    PlanMemoryEngine.applyPropagatedLoad(decided, top: top, to: dst)
                }
            }
        }
        // The check before anything is saved: every converted, non-edited, non-deload item carries its reference's prescription (or says why not),
        // and an item with no reference is exactly as it was.
        var problems: [String] = []
        for (session, item) in order {
            let key = item.persistentModelID
            let what = "\(session.dayLabel ?? "?") W\(session.weekIndex) \(item.exerciseNameSnapshot ?? item.exerciseId)"
            if unmatchedIDs.contains(key) {
                if let b = before[key], SameWeekSnapshot(item) != b { problems.append("\(what): left as it is, but changed") }
            } else if !item.planEdited, let e = expected[key], PrescriptionSig(item) != e {
                problems.append("\(what): prescription does not match its \(keep.uppercased())-week reference")
            }
        }
        let changes: [SameWeekChange] = order.compactMap { (session, item) in
            guard !unmatchedIDs.contains(item.persistentModelID), let b = before[item.persistentModelID] else { return nil }
            let after = SameWeekSnapshot(item)
            return SameWeekChange(session: session, item: item, before: b, after: after, notes: notes[item.persistentModelID] ?? [],
                                  keptAsEdited: item.planEdited)
        }
        return SameWeekOutcome(changes: changes, unmatched: unmatched, problems: problems)
    }

    // MARK: Apply

    /// Applies the conversion. `backupTaken` says the caller made a verified backup FIRST (the screen goes through `SeedBackupGuard`); nothing is written
    /// without one. Writes an undo record.
    @discardableResult
    static func applySameEveryWeek(_ plan: SameWeekPlan, backupTaken: Bool, backupName: String? = nil, in context: ModelContext,
                                   undoDirectory: URL = sameWeekUndoDirectory(), hooks: ApplyHooks = ApplyHooks()) throws -> SameWeekResult {
        guard backupTaken else { throw SameWeekError.verificationFailed(["no backup was taken first"]) }
        guard plan.isApplicable else { throw SameWeekError.refused(plan.refusal ?? .noUnstartedSessions) }
        let meso = plan.meso
        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }
        if context.hasChanges { try context.save() }

        let history = historyFingerprints(meso)
        let outcome = performSameWeek(meso: meso, keep: plan.keep, context: context)
        var problems: [String] = outcome.problems
        if history != historyFingerprints(meso) { problems.append("a completed or started session would change") }
        if outcome.changes.map(\.itemID) != plan.changes.map(\.itemID) { throw { context.rollback(); return SameWeekError.planStale }() }
        for c in outcome.changes {
            if c.item.waveRaw != nil { problems.append("\(c.session.dayLabel ?? "?") \(c.item.exerciseId): wave letter not cleared") }
        }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }
        guard problems.isEmpty else { context.rollback(); throw SameWeekError.verificationFailed(problems) }

        // The undo record first (a failed write leaves nothing changed).
        let record = SameWeekUndoRecord(mesoID: meso.id?.uuidString ?? "", createdAt: Date(), backupFile: backupName ?? "",
                                        items: outcome.changes.map { .init(itemID: $0.itemID, before: $0.before) })
        var undoURL: URL?
        do {
            if hooks.forceSaveFailure { throw ForcedSameWeekSaveFailure() }
            undoURL = try writeUndoRecord(record, to: undoDirectory)
            try context.save()
        } catch {
            context.rollback()
            if let undoURL { try? FileManager.default.removeItem(at: undoURL) }
            throw SameWeekError.saveFailed("\(error)")
        }
        return SameWeekResult(sessionsChanged: Set(outcome.changes.map { $0.session.persistentModelID }).count, itemsChanged: outcome.changes.count, undoURL: undoURL)
    }

    private struct ForcedSameWeekSaveFailure: Error {}

    // MARK: Undo

    struct SameWeekUndoRecord: Codable {
        struct Entry: Codable { let itemID: String; let before: SameWeekSnapshot }
        let mesoID: String
        let createdAt: Date
        let backupFile: String
        let items: [Entry]
    }

    static func sameWeekUndoDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SameEveryWeekUndo", isDirectory: true)
    }

    private static func undoURL(forMeso id: String, in dir: URL) -> URL { dir.appendingPathComponent("undo-\(id).json") }

    private static func writeUndoRecord(_ record: SameWeekUndoRecord, to dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = undoURL(forMeso: record.mesoID, in: dir)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(record).write(to: url, options: .atomic)
        return url
    }

    static func sameWeekUndoRecord(for meso: MesoBlock, in dir: URL = sameWeekUndoDirectory()) -> SameWeekUndoRecord? {
        guard let id = meso.id?.uuidString, let data = try? Data(contentsOf: undoURL(forMeso: id, in: dir)) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SameWeekUndoRecord.self, from: data)
    }

    /// Puts every converted item back as it was, unless its session has been started or finished since (those are left exactly as they are).
    @discardableResult
    static func undoSameEveryWeek(meso: MesoBlock, in context: ModelContext, undoDirectory: URL = sameWeekUndoDirectory()) throws -> (restored: Int, left: Int) {
        guard let record = sameWeekUndoRecord(for: meso, in: undoDirectory) else { return (0, 0) }
        let byID = Dictionary(uniqueKeysWithValues: meso.sessions.flatMap { s in s.items.map { (($0.id?.uuidString ?? "\($0.persistentModelID)"), (s, $0)) } })
        var restored = 0, left = 0
        for entry in record.items {
            guard let (session, item) = byID[entry.itemID], SessionEditSafety.isSafeToModify(session) else { left += 1; continue }
            entry.before.restore(item)
            restored += 1
        }
        try context.save()
        try? FileManager.default.removeItem(at: undoURL(forMeso: record.mesoID, in: undoDirectory))
        return (restored, left)
    }
}

// MARK: - What a skip moved on (read by Undo skip)

/// The hand-forward of one skip, item by item: what each later item held before it and after it. Kept in a file beside the store, not in
/// it, so a backup is the same with or without it.
extension SessionItemEditService {

    struct SkipRecord: Codable {
        struct Entry: Codable { let sessionID: String; let itemID: String; let before: SameWeekSnapshot; let after: SameWeekSnapshot }
        let skippedAt: Date
        let items: [Entry]
    }

    static func skipRecordDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SkipUndo", isDirectory: true)
    }

    /// Named by the session's id and nothing else. A session or item without one (the launch backfill gives every stored one an id) is not
    /// recorded.
    private static func skipRecordURL(_ session: Session, in dir: URL) -> URL? {
        session.id.map { dir.appendingPathComponent("skip-\($0.uuidString).json") }
    }

    /// Removes every record that can no longer be used: its session is deleted, is not skipped any more, or its block has ended. Call it
    /// after a save that does any of those; launch calls it too.
    static func pruneSkipRecords(in context: ModelContext, directory: URL = skipRecordDirectory()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty, let sessions = try? context.fetch(FetchDescriptor<Session>()) else { return }
        let live = Set(sessions.filter { $0.skippedAt != nil && $0.meso.map { $0.status != .archived } == true }
            .compactMap { skipRecordURL($0, in: directory)?.lastPathComponent })
        for file in files where !live.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
    }

    /// The record of this skip of `session`: nil when it was not skipped here (another device, a restored backup, an earlier version).
    static func skipRecord(of session: Session, in dir: URL = skipRecordDirectory()) -> SkipRecord? {
        guard let skippedAt = session.skippedAt, let url = skipRecordURL(session, in: dir), let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(SkipRecord.self, from: data),
              abs(record.skippedAt.timeIntervalSince(skippedAt)) < 1 else { return nil }
        return record
    }

    private static func itemSnapshots(besides session: Session, in context: ModelContext) -> [(Session, SessionItem, SameWeekSnapshot)] {
        ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { $0 !== session }
            .flatMap { s in s.items.map { (s, $0, SameWeekSnapshot($0)) } }
    }

    /// A record that cannot be written only costs Undo skip the way back for the later loads, which it then says.
    private static func writeSkipRecord(of session: Session, before: [(Session, SessionItem, SameWeekSnapshot)],
                                        in context: ModelContext, to dir: URL) {
        guard let skippedAt = session.skippedAt, let url = skipRecordURL(session, in: dir) else { return }
        var entries: [SkipRecord.Entry] = []
        for (s, item, old) in before {
            let new = SameWeekSnapshot(item)
            guard new != old else { continue }
            guard let sessionID = s.id?.uuidString, let itemID = item.id?.uuidString else { return }     // part of a record is no record
            entries.append(SkipRecord.Entry(sessionID: sessionID, itemID: itemID, before: old, after: new))
        }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(SkipRecord(skippedAt: skippedAt, items: entries)).write(to: url, options: .atomic)
        } catch {
            print("⚠️ Could not record what the skip moved on: \(error)")
        }
    }
}

// MARK: - Undo skip

extension SessionItemEditService {

    struct UndoSkipPlan {
        let session: Session
        /// Where it goes: the date it has, unless another session holds that day.
        let date: Date
        /// The session holding the day it had; nil when it goes back there.
        let occupant: Session?
        /// Later sessions that go back to what they held before the skip.
        let restores: [Session]
        /// Later sessions the skip wrote that have been started or changed since: left as they are.
        let keeps: [Session]
        /// False when this skip left no record, so nothing can be said about what it moved on.
        let onRecord: Bool
        /// Fixed days only: the day lands where a waiting block has begun.
        let blockedByNextStart: Date?
        fileprivate let entries: [(item: SessionItem, before: SameWeekSnapshot)]
        /// A Flexible block: `date` comes from laying the whole block out again, and `moves` are the other sessions that move with it.
        var laidOut = false
        var moves: [ShiftedSession] = []
    }

    /// What Undo skip would do to `session`. nil when it is not a skipped, unfinished session of the current block.
    static func planUndoSkip(_ session: Session, context: ModelContext, now: Date = Date(), calendar: Calendar = .current,
                             recordDirectory: URL = skipRecordDirectory()) -> UndoSkipPlan? {
        guard session.skippedAt != nil, session.status != .completed, let meso = session.meso, meso.status == .active else { return nil }
        let today = calendar.startOfDay(for: now)
        let held = Dictionary(BlockReschedule.standing(besides: [session], context: context)
            .map { (calendar.startOfDay(for: $0.date), $0) }, uniquingKeysWith: { a, _ in a })

        let had = calendar.startOfDay(for: session.date)
        var day = had
        if held[had] != nil {
            day = max(calendar.date(byAdding: .day, value: 1, to: had) ?? had, today)
            while held[day] != nil { day = calendar.date(byAdding: .day, value: 1, to: day) ?? day }
        }
        let shift = calendar.dateComponents([.day], from: had, to: day).day ?? 0
        var date = calendar.date(byAdding: .day, value: shift, to: session.date) ?? day

        let start = meso.style == .flexible ? nil : BlockReschedule.nextBlockStart(context: context, now: now, calendar: calendar)
        let blocked = start.flatMap { shift > 0 && day >= $0 ? $0 : nil }

        let record = skipRecord(of: session, in: recordDirectory)
        let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        let sessionsByKey = Dictionary(all.compactMap { s in s.id.map { ($0.uuidString, s) } }, uniquingKeysWith: { a, _ in a })
        var restores: [Session] = [], keeps: [Session] = [], entries: [(item: SessionItem, before: SameWeekSnapshot)] = []
        for (key, written) in Dictionary(grouping: record?.items ?? [], by: \.sessionID) {
            guard let target = sessionsByKey[key] else { continue }        // deleted since: nothing to put back
            let items = Dictionary(target.items.compactMap { i in i.id.map { ($0.uuidString, i) } }, uniquingKeysWith: { a, _ in a })
            // All of the session or none of it: every item must still hold exactly what the skip wrote.
            let matched = written.compactMap { entry -> (item: SessionItem, before: SameWeekSnapshot)? in
                guard let item = items[entry.itemID], !item.planEdited else { return nil }
                var now = SameWeekSnapshot(item), wrote = entry.after
                now.updatedAt = nil; wrote.updatedAt = nil
                return now == wrote ? (item, entry.before) : nil
            }
            if BlockReschedule.isUnstarted(target), matched.count == written.count {
                restores.append(target); entries += matched
            } else {
                keeps.append(target)
            }
        }
        // A Flexible block: the whole block laid out with this session back in it, on the loads and sets the undo puts back.
        let restored = Dictionary(entries.map { ($0.item.persistentModelID, $0.before.targetSets) }, uniquingKeysWith: { a, _ in a })
        let stored = meso.sessions.map { s -> BlockReschedule.Slot in
            let slot = BlockReschedule.Slot(s)
            slot.lifts = s.items.map { ($0.exerciseId, restored[$0.persistentModelID] ?? $0.targetSets) }
            if s === session { slot.skippedAt = nil; slot.date = date; slot.unstarted = !s.hasLoggedSet }
            return slot
        }
        var moves: [ShiftedSession] = []
        let laid = BlockReschedule.relaid(stored, of: meso, context: context, now: now, calendar: calendar)
        if let laid {
            for slot in stored.sorted(by: { ($0.weekIndex, $0.programIndex ?? 0) < ($1.weekIndex, $1.programIndex ?? 0) }) {
                guard let s = slot.session, let new = laid[ObjectIdentifier(slot)] else { continue }
                if s === session { date = new }
                else if new != s.date { moves.append(ShiftedSession(session: s, oldDate: s.date, newDate: new, oldWeek: s.weekIndex, newWeek: s.weekIndex)) }
            }
        }
        return UndoSkipPlan(session: session, date: date, occupant: held[had], restores: restores.sorted(by: ProgramOrder.precedes),
                            keeps: keeps.sorted(by: ProgramOrder.precedes), onRecord: record != nil, blockedByNextStart: blocked, entries: entries,
                            laidOut: laid != nil, moves: moves)
    }

    /// Makes `session` unstarted again and reverses its hand-forward, as `planUndoSkip` says. Set skip marks the skip cleared stay cleared.
    @discardableResult
    static func undoSkip(_ session: Session, context: ModelContext, now: Date = Date(), calendar: Calendar = .current,
                         recordDirectory: URL = skipRecordDirectory()) throws -> Bool {
        guard let plan = planUndoSkip(session, context: context, now: now, calendar: calendar, recordDirectory: recordDirectory),
              plan.blockedByNextStart == nil else { return false }
        for entry in plan.entries { entry.before.restore(entry.item) }
        session.skippedAt = nil
        session.status = .planned
        if !calendar.isDate(session.date, inSameDayAs: plan.date) {
            session.date = plan.date
            if session.plannedDate != nil { session.plannedDate = plan.date }
        }
        for move in plan.moves {
            move.session.date = move.newDate
            if move.session.plannedDate != nil { move.session.plannedDate = move.newDate }
        }
        do { try context.save() } catch { context.rollback(); throw error }
        if let url = skipRecordURL(session, in: recordDirectory) { try? FileManager.default.removeItem(at: url) }
        return true
    }
}

// MARK: - A swap made twice running

/// A lift used in place of the planned one in this session and in the one before it on the same program day: offered as the plan.
struct RepeatedSwap: Equatable {
    let day: String?
    /// The planned lift and the one used instead (canonical ids).
    let from: String
    let to: String
    /// The names the two cards show.
    var fromName = ""
    var toName = ""
    /// Which row of the planned lift was swapped out: 0 the first, 1 the second.
    var occurrence = 0

    static func == (a: RepeatedSwap, b: RepeatedSwap) -> Bool { a.key == b.key }

    var key: String { [day ?? "", from, to].joined(separator: "|") }

    /// The offers a just finished session makes, in the card order. Y is offered in place of X when:
    /// - this session and the previous one of the day both record Y as swapped in for X (`SessionItem.replacedExerciseId`); or
    /// - one of them has no record (sessions from before it was kept): X is then the recorded lift, or else the one the next session
    ///   of the day has at Y's place, and is asked about only when X is in neither session and Y in no session of the day still to do.
    /// So a reorder alone is never asked about: a lift that only moved is in the session, and in the sessions still to do.
    static func offers(after session: Session, context: ModelContext, now: Date = Date()) -> [RepeatedSwap] {
        guard let meso = session.meso, meso.status == .active, session.status == .completed,
              !meso.sessions.contains(where: { $0.status == .inProgress }) else { return [] }
        func id(_ item: SessionItem) -> String { ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) }
        func record(_ item: SessionItem) -> String? { item.replacedExerciseId.map(ExerciseCatalog.canonicalExerciseId(for:)) }
        func ids(_ s: Session) -> Set<String> { Set(s.items.map(id)) }
        func ended(_ s: Session) -> Date { s.completedAt ?? s.date }
        let sameDay = meso.sessions.filter { $0 !== session && SessionDayLabelMatcher.matches($0, session) }
        let remaining = sameDay.filter { $0.skippedAt == nil && SessionEditSafety.isSafeToModify($0) }.sorted { $0.date < $1.date }
        guard let previous = sameDay.filter({ $0.isPerformed && ended($0) < ended(session) }).max(by: { ended($0) < ended($1) }),
              let next = remaining.first
        else { return [] }
        let used = ids(session), before = ids(previous), planned = Set(remaining.flatMap { $0.items.map(id) })
        let toDo = remaining.flatMap { $0.items.sorted { $0.order < $1.order } }
        return session.items.sorted { $0.order < $1.order }.compactMap { item in
            let to = id(item)
            let earlier = previous.items.filter { id($0) == to }
            guard !earlier.isEmpty else { return nil }
            let here = record(item), there = Set(earlier.compactMap(record))
            let from: String
            if let here, there.contains(here) {
                from = here
            } else {
                if here != nil && !there.isEmpty || there.count > 1 { return nil }      // two sessions that swapped out different lifts
                guard let x = here ?? there.first ?? next.items.first(where: { $0.order == item.order }).map(id),
                      !used.contains(x), !before.contains(x), !planned.contains(to) else { return nil }
                from = x
            }
            guard from != to, let planItem = toDo.first(where: { id($0) == from }) else { return nil }
            // The swapped row's place among the rows the plan has as X.
            let asPlanned = session.items.filter { (record($0) ?? id($0)) == from }.sorted { $0.order < $1.order }
            let offer = RepeatedSwap(day: session.dayLabel, from: from, to: to,
                                     fromName: ExerciseCatalog.name(of: planItem), toName: ExerciseCatalog.name(of: item),
                                     occurrence: asPlanned.firstIndex { $0 === item } ?? 0)
            guard meso.declinedSwaps?.contains(offer.key) != true,
                  offer.plan(in: meso, context: context, now: now).isApplicable else { return nil }
            return offer
        }
    }

    /// Replace, for every remaining session of the day.
    func plan(in meso: MesoBlock, context: ModelContext, now: Date = Date()) -> SessionItemEditService.ReplacePlan {
        SessionItemEditService.planReplace(meso: meso, dayLabel: day, from: from, to: to, scope: .allRemaining, context: context, now: now,
                                           occurrence: occurrence)
    }

    func decline(in meso: MesoBlock, context: ModelContext) throws {
        guard meso.declinedSwaps?.contains(key) != true else { return }
        meso.declinedSwaps = (meso.declinedSwaps ?? []) + [key]
        try context.save()
    }
}

// MARK: - Naming what a change leaves out

/// "Skipped 1: Jan 5, edited by you". One line per reason; only the hand-edited ones can be included.
enum SkippedSessions {
    static let editedByYou = "edited by you"
    static let include = "Include it"
    static let includeSeveral = "Include them"

    static func lines(_ entries: [(date: Date, reason: String)]) -> [String] {
        var reasons: [String] = []
        for e in entries where !reasons.contains(e.reason) { reasons.append(e.reason) }
        if let at = reasons.firstIndex(of: editedByYou) { reasons.insert(reasons.remove(at: at), at: 0) }
        return reasons.map { reason in
            let dates = entries.filter { $0.reason == reason }.map(\.date).sorted()
            return "Skipped \(dates.count): \(dates.map { $0.formatted(.dateTime.month(.abbreviated).day()) }.joined(separator: ", ")), \(reason)"
        }
    }
}
