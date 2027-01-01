import Foundation
import SwiftData

struct ProgramPlanPropagationService {

    /// What a propagation would touch, computed without writing anything.
    struct Preview: Equatable {
        /// Future planned sessions that will receive the edit.
        var sessionsToChange: Int
        /// Items the lifter edited by hand on those sessions. They are left exactly as they are.
        var editedItemsSkipped: Int
        /// Sessions on which at least one edited item is skipped.
        var sessionsWithSkippedItems: Int
    }

    /// The wave letters of a session. `deload` is not a letter: a deload week of a letterless block is still a Lower C of that block.
    private static func waveLetters(_ session: Session) -> Set<String> {
        Set(session.items.compactMap { $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty && $0 != "deload" })
    }

    /// A scheduled or inserted deload week: its items are on the deload wave, with their own sets, reps and RIR. A working prescription
    /// is never copied onto them.
    static func isDeloadSession(_ session: Session) -> Bool {
        session.items.contains { $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == "deload" }
    }

    /// A new exercise for a deload week: the week's own deload prescription (read off one of its deload items: sets, rep band, RIR, no
    /// intensifier), on the deload wave, with no load. The scheduled-deload pass sizes the load from the lift's history.
    static func deloadItem(for src: SessionItem, in target: Session) -> SessionItem? {
        guard let t = target.items.first(where: { $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == "deload" }) else { return nil }
        let n = max(1, t.targetSets)
        return SessionItem(
            order: src.order, exerciseId: src.exerciseId, exerciseNameSnapshot: src.exerciseNameSnapshot,
            targetReps: t.targetReps, targetSets: n, targetRIR: t.targetRIR, suggestedLoad: 0,
            waveRaw: t.waveRaw, priorityRaw: src.priorityRaw, setMin: n, setMax: n,
            repMin: t.repMin, repMax: t.repMax, targetRIRMin: t.targetRIRMin, targetRIRMax: t.targetRIRMax,
            intensifierRaw: IntensifierType.none.rawValue,
            plannedRepsBySet: Array(repeating: t.targetReps, count: n),
            plannedLoadsBySet: Array(repeating: 0.0, count: n),
            plannedRIRsBySet: Array(repeating: t.targetRIR, count: n),
            actualReps: Array(repeating: 0, count: n),
            actualLoads: Array(repeating: 0.0, count: n),
            actualRIRs: RIREntry.unsetArray(count: n),
            usedRestPauseFlags: Array(repeating: false, count: n),
            restPausePatternsBySet: Array(repeating: "", count: n),
            dropSetPatternsBySet: Array(repeating: "", count: n),
            setFeedbackBySet: Array(repeating: "", count: n),
            pumpRatingsBySet: Array(repeating: 0, count: n)
        )
    }

    /// The sessions a propagation from `source` may change: still ahead (`StillAhead`), planned, in a LATER week of the same meso, SAME day slot
    /// (`DaySlot`: dayLabel plus its place among that week's sessions of the label, by programIndex), SAME wave letter(s). Never the
    /// source itself. The weekday is not part of it, so a session slid to another day still receives the edit; a later week with
    /// no session at that place is skipped (no fallback to another occurrence).
    static func targets(from source: Session, in context: ModelContext, now: Date = Date()) -> [Session] {
        guard !WavePrescriptionGuard.isWaveBasedBlock(source), let slot = source.daySlot else { return [] }
        let today = Calendar.current.startOfDay(for: now)
        let pool: [Session]
        if let meso = source.meso { pool = meso.sessions } else { return [] }
        let waves = waveLetters(source)
        var out: [Session] = []
        for (week, sessions) in Dictionary(grouping: pool, by: { $0.weekIndex }) where week > source.weekIndex {
            let slots = DaySlot.slots(ofWeek: sessions)
            out += sessions.filter {
                $0.status == .planned && StillAhead.holds($0, byDate: $0.date > today) && slots[$0.persistentModelID] == slot && waveLetters($0) == waves
            }
        }
        return out.sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
    }

    /// The later sessions of the source's place that a propagation does not fully reach, with why. Only `edited` ones can be included.
    static func skips(from source: Session, in context: ModelContext, now: Date = Date()) -> [(date: Date, reason: String)] {
        guard !WavePrescriptionGuard.isWaveBasedBlock(source), let slot = source.daySlot, let meso = source.meso else { return [] }
        let reached = Set(targets(from: source, in: context, now: now).map(\.persistentModelID))
        let waves = waveLetters(source), ids = Set(source.items.map(\.exerciseId))
        var out: [(date: Date, reason: String)] = []
        for (week, sessions) in Dictionary(grouping: meso.sessions, by: { $0.weekIndex }) where week > source.weekIndex {
            let slots = DaySlot.slots(ofWeek: sessions)
            for s in sessions where slots[s.persistentModelID] == slot && waveLetters(s) == waves {
                if !reached.contains(s.persistentModelID) {
                    if s.status == .inProgress { out.append((s.date, "in progress")) }
                    continue
                }
                // A hand-edited lift is left when the source has it (its plan) or no longer has it (its removal).
                if s.items.contains(where: { $0.planEdited && (!isDeloadSession(s) || !ids.contains($0.exerciseId)) }) {
                    out.append((s.date, SkippedSessions.editedByYou))
                } else if isDeloadSession(s) {
                    out.append((s.date, "deload week, keeps its own sets and reps"))
                }
            }
        }
        return out.sorted { $0.date < $1.date }
    }

    static func preview(from source: Session, in context: ModelContext, now: Date = Date()) -> Preview {
        var skipped = 0, sessionsSkipping = 0
        let targets = targets(from: source, in: context, now: now)
        for t in targets {
            let n = t.items.filter { $0.planEdited }.count
            skipped += n
            if n > 0 { sessionsSkipping += 1 }
        }
        return Preview(sessionsToChange: targets.count, editedItemsSkipped: skipped, sessionsWithSkippedItems: sessionsSkipping)
    }

    /// Pushes the plan (exercise list + plan fields) from a Program session into future sessions that are still planned.
    ///
    /// Scope (see `targets`): planned, future, a later week of the same meso, same day slot AND same wave letter.
    /// Items the lifter edited by hand (`planEdited`) on a target are skipped, never overwritten or deleted; the returned
    /// preview says how many.
    ///
    /// Alignment strategy: match by exerciseId, not position.
    /// - Matched items: update plan fields only, never overwrite exerciseId
    /// - New items in source: append to future
    /// - Items in future not in source: delete (unless edited)
    ///
    /// Callers must save after calling, and should have asked the lifter first (`preview`).
    @discardableResult
    static func applyPlanEditsForward(
        from programSession: Session,
        in context: ModelContext,
        includeEdited: Bool = false,
        now: Date = Date()
    ) -> Preview {
        // Wave-based blocks are never valid targets: the copy below rewrites
        // `waveRaw` and the whole rep/RIR/set prescription, which flattens a DUP
        // block's B and C weeks into its A week.
        guard !WavePrescriptionGuard.isWaveBasedBlock(programSession) else {
            print("⛔️ applyPlanEditsForward skipped: wave-based block, plan edits stay on this session.")
            return Preview(sessionsToChange: 0, editedItemsSkipped: 0, sessionsWithSkippedItems: 0)
        }

        let result = preview(from: programSession, in: context, now: now)
        let futurePlannedSameDay = targets(from: programSession, in: context, now: now)
        print("ℹ️ Propagation: \(futurePlannedSameDay.count) sessions, \(result.editedItemsSkipped) edited items skipped")

        let customExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let sourceItems = programSession.items.sorted { $0.order < $1.order }
            let sourceIds = Set(sourceItems.map { $0.exerciseId })

            for future in futurePlannedSameDay {

                // 1) Delete future items not present in source
                let toDelete = future.items.filter { !sourceIds.contains($0.exerciseId) && (includeEdited || !$0.planEdited) }
                for item in toDelete {
                    context.delete(item)
                }

                // 2) Update matched items — plan fields only, never exerciseId. A deload week keeps its own prescription.
                for src in sourceItems where !isDeloadSession(future) {
                    if let dst = future.items.first(where: { $0.exerciseId == src.exerciseId }), includeEdited || !dst.planEdited {
                        let fingerprint = dst.writeFingerprint()
                        defer { dst.stampIfChanged(since: fingerprint) }
                        dst.order = src.order
                        dst.takePlan(from: src, bodyweight: ExerciseCatalog.isBodyweight(exerciseId: src.exerciseId, customExercises: customExercises))
                    }
                }

                // 3) Append source items not yet in future
                let futureIds = Set(future.items.map { $0.exerciseId })  // edited items count as present, so they are not duplicated
                for src in sourceItems {
                    guard !futureIds.contains(src.exerciseId) else { continue }

                    if isDeloadSession(future) {
                        guard let deloadItem = deloadItem(for: src, in: future) else { continue }
                        context.insert(deloadItem)
                        future.items.append(deloadItem)
                        continue
                    }
                    let setCount = max(0, src.effectivePrescribedSets)
                    let newItem = SessionItem(
                        order: src.order,
                        exerciseId: src.exerciseId,
                        exerciseNameSnapshot: src.exerciseNameSnapshot,
                        targetReps: src.targetReps,
                        targetSets: setCount,
                        targetRIR: src.targetRIR,
                        suggestedLoad: src.suggestedLoad,
                        waveRaw: src.waveRaw,
                        priorityRaw: src.priorityRaw,
                        setMin: src.setMin,
                        setMax: src.setMax,
                        repMin: src.repMin,
                        repMax: src.repMax,
                        targetRIRMin: src.targetRIRMin,
                        targetRIRMax: src.targetRIRMax,
                        intensifierRaw: src.intensifierRaw,
                        intensifierNotes: src.intensifierNotes,
                        prescriptionNotes: src.prescriptionNotes,
                        plannedRepsBySet: src.plannedRepsBySet,
                        plannedLoadsBySet: src.plannedLoadsBySet,
                        plannedRIRsBySet: src.plannedRIRsBySet,
                        actualReps: Array(repeating: 0, count: setCount),
                        actualLoads: Array(repeating: 0.0, count: setCount),
                        actualRIRs: RIREntry.unsetArray(count: setCount)
                    )
                    newItem.takePlan(from: src, bodyweight: ExerciseCatalog.isBodyweight(exerciseId: src.exerciseId, customExercises: customExercises))
                    context.insert(newItem)
                    future.items.append(newItem)
                }
            }

        return result
    }
}

// MARK: - Behind a backup

extension ProgramPlanPropagationService {
    /// Apply-forward as the Program tab runs it: the same verified backup as Change prescription comes first. Nothing is written until
    /// it exists; a failed one leaves `backupGuard` showing the error, with its own ways on.
    @MainActor
    static func applyForwardAfterBackup(from session: Session, includeEdited: Bool, in context: ModelContext, backupGuard: SeedBackupGuard) {
        backupGuard.run(container: context.container) {
            applyPlanEditsForward(from: session, in: context, includeEdited: includeEdited)
            do { try context.save() } catch { print("⚠️ Failed to apply plan to future sessions: \(error)") }
        }
    }
}

// MARK: - Apply to the block (by exercise)

extension ProgramPlanPropagationService {
    /// Planned sessions still ahead (`StillAhead`) of the SOURCE's meso with the same (trimmed) dayLabel. Never another meso.
    static func blockTargets(from source: Session, in context: ModelContext, now: Date = Date()) -> [Session] {
        guard !WavePrescriptionGuard.isWaveBasedBlock(source), let meso = source.meso else { return [] }
        let label = source.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !label.isEmpty else { return [] }
        let today = Calendar.current.startOfDay(for: now)
        return meso.sessions.filter {
            $0.id != source.id && $0.status == .planned && StillAhead.holds($0, byDate: $0.date > today) && !isDeloadSession($0) &&
            ($0.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == label
        }
    }

    static func blockPreview(from source: Session, in context: ModelContext) -> Preview {
        var skipped = 0, sessionsSkipping = 0
        let targets = blockTargets(from: source, in: context)
        for t in targets {
            let n = t.items.filter { $0.planEdited }.count
            skipped += n
            if n > 0 { sessionsSkipping += 1 }
        }
        return Preview(sessionsToChange: targets.count, editedItemsSkipped: skipped, sessionsWithSkippedItems: sessionsSkipping)
    }

    /// Copies the source's plan onto each block target, BY EXERCISE: a source lift is paired with the target's item of the same canonical
    /// exerciseId (a lift done twice in a session pairs first with first, second with second). A lift the target does not have is
    /// skipped: never added, never put in another lift's place; a target lift the source does not have is left exactly as it is.
    /// Hand-edited items (`planEdited`) keep their prescription and their place. The order of the paired lifts follows the source's.
    /// Never touches an item's exerciseId. Callers save.
    @discardableResult
    static func applyToBlock(from source: Session, in context: ModelContext) -> Preview {
        let result = blockPreview(from: source, in: context)
        let customExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let sourceItems = source.items.sorted { $0.order < $1.order }
        for other in blockTargets(from: source, in: context) {
            let targetItems = other.items.sorted { $0.order < $1.order }
            var available: [String: [SessionItem]] = [:]
            for t in targetItems where !t.planEdited {
                available[ExerciseCatalog.canonicalExerciseId(for: t.exerciseId), default: []].append(t)
            }
            var pairs: [(src: SessionItem, dst: SessionItem)] = []
            for src in sourceItems {
                let key = ExerciseCatalog.canonicalExerciseId(for: src.exerciseId)
                guard var queue = available[key], !queue.isEmpty else { continue }
                pairs.append((src, queue.removeFirst()))
                available[key] = queue
            }
            for pair in pairs {
                let src = pair.src, dst = pair.dst
                let fingerprint = dst.writeFingerprint()
                defer { dst.stampIfChanged(since: fingerprint) }
                dst.takePlan(from: src, bodyweight: ExerciseCatalog.isBodyweight(exerciseId: src.exerciseId, customExercises: customExercises))
            }
            // Order: the paired lifts take the places the paired lifts held, in the source's order; every other item keeps its place.
            arrange(other, like: sourceItems) { !$0.planEdited }
        }
        return result
    }
}

// MARK: - A reorder carried forward

/// A reorder on one session, applied to the rest of that program day: the lifts' order and nothing else.
extension ProgramPlanPropagationService {
    /// The later unstarted sessions of the source's program day: same block, same (trimmed) dayLabel, whatever their wave letter,
    /// deload weeks included. Later by program order where the block is followed that way, by date otherwise.
    static func orderTargets(from source: Session, calendar: Calendar = .current) -> [Session] {
        guard let meso = source.meso else { return [] }
        let label = source.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !label.isEmpty else { return [] }
        let day = calendar.startOfDay(for: source.date)
        return meso.sessions.filter { other in
            guard other.persistentModelID != source.persistentModelID, other.status == .planned, BlockReschedule.isUnstarted(other),
                  (other.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == label else { return false }
            if ProgramOrder.applies(to: source), ProgramOrder.applies(to: other) { return ProgramOrder.precedes(source, other) }
            return calendar.startOfDay(for: other.date) > day
        }
    }

    /// Puts each later session's lifts in the source's order (`arrange`). Returns how many sessions changed. Callers save.
    @discardableResult
    static func applyOrderForward(from source: Session, calendar: Calendar = .current) -> Int {
        let sourceItems = source.items.sorted { $0.order < $1.order }
        return orderTargets(from: source, calendar: calendar).filter { arrange($0, like: sourceItems) }.count
    }

    /// Reorders `session`'s items to follow `sourceItems`, writing `order` only. Lifts pair by canonical exercise, one listed twice by
    /// position. The paired items take the places the paired items held; an item with no pair (or not `movable`) keeps its place, and a
    /// source lift the session lacks is skipped. True when the order changed; a session already in order is not renumbered.
    @discardableResult
    static func arrange(_ session: Session, like sourceItems: [SessionItem], movable: (SessionItem) -> Bool = { _ in true }) -> Bool {
        let items = session.items.sorted { $0.order < $1.order }
        var available: [String: [SessionItem]] = [:]
        for item in items where movable(item) {
            available[ExerciseCatalog.canonicalExerciseId(for: item.exerciseId), default: []].append(item)
        }
        var inSourceOrder: [SessionItem] = []
        for source in sourceItems {
            let key = ExerciseCatalog.canonicalExerciseId(for: source.exerciseId)
            guard var queue = available[key], !queue.isEmpty else { continue }
            inSourceOrder.append(queue.removeFirst())
            available[key] = queue
        }
        let paired = Set(inSourceOrder.map(ObjectIdentifier.init))
        var next = inSourceOrder[...]
        let arranged = items.map { paired.contains(ObjectIdentifier($0)) ? next.removeFirst() : $0 }
        guard arranged.map(ObjectIdentifier.init) != items.map(ObjectIdentifier.init) else { return false }
        var place = 0
        for item in arranged {
            place += 1
            if item.order != place { item.order = place }
        }
        return true
    }
}

// MARK: - Renaming a day type

/// Renaming a day ("Push" -> "Upper A") rewrites the label on EVERY session of that day type in the same meso, planned,
/// in-progress and completed, so the data that pairs sessions by dayLabel stays one chain:
///  - `PlanMemoryEngine.nextTargetItem` (carry-forward) pairs a finished session with the next one by meso + EXACT dayLabel
///    + wave letter, so a half-renamed block stops carrying loads forward;
///  - `LoadProjectionService` (Auto+), `CoachingEngine` and `SessionItemEditService` match the same way;
///  - History cards show `SessionHistory.dayLabelSnapshot` before the session's own label, so the snapshots of the renamed
///    completed sessions are rewritten too;
///  - MesoComparison and the summaries read the sessions' labels, which are all renamed together.
/// Other mesos are never touched.
enum DayLabelRename {

    struct Plan: Equatable {
        var oldLabel: String
        var newLabel: String
        var planned: Int
        var completed: Int
        var other: Int
        var sessionCount: Int { planned + completed + other }
    }

    enum Failure: Error, Equatable {
        case emptyLabel
        case unchanged
        case collidesWithAnotherDay(String)
    }

    private static func key(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Sessions of `session`'s day type in its meso (exact label, as carry-forward compares it), the session itself included.
    static func targets(of session: Session) -> [Session] {
        guard let meso = session.meso else { return [session] }
        let label = session.dayLabel
        return meso.sessions.filter { $0.id == session.id || SessionDayLabelMatcher.matches($0.dayLabel, label) }
    }

    static func plan(renaming session: Session, to newLabel: String) -> Result<Plan, Failure> {
        let trimmed = key(newLabel)
        guard !trimmed.isEmpty else { return .failure(.emptyLabel) }
        guard trimmed != key(session.dayLabel) else { return .failure(.unchanged) }
        if let meso = session.meso {
            let mine = Set(targets(of: session).map(\.id))
            if meso.sessions.contains(where: { !mine.contains($0.id) && key($0.dayLabel).lowercased() == trimmed.lowercased() }) {
                return .failure(.collidesWithAnotherDay(trimmed))
            }
        }
        let t = targets(of: session)
        return .success(Plan(
            oldLabel: key(session.dayLabel), newLabel: trimmed,
            planned: t.filter { $0.status == .planned }.count,
            completed: t.filter { $0.status == .completed }.count,
            other: t.filter { $0.status == .inProgress }.count))
    }

    /// All or nothing: every target is renamed and saved together, or none is.
    @discardableResult
    static func apply(renaming session: Session, to newLabel: String, in context: ModelContext) throws -> Plan {
        let plan: Plan
        switch Self.plan(renaming: session, to: newLabel) {
        case .success(let p): plan = p
        case .failure(let f): throw f
        }
        let t = targets(of: session)
        let ids = Set(t.map(\.id))
        do {
            for s in t { s.dayLabel = plan.newLabel }
            let histories = (try? context.fetch(FetchDescriptor<SessionHistory>())) ?? []
            for h in histories { if let sid = h.sessionId, ids.contains(sid) { h.dayLabelSnapshot = plan.newLabel } }
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return plan
    }
}
