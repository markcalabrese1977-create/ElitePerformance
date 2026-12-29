import Foundation
import SwiftData

extension Session {
    /// True for a session the lifter added to a program ("Add Session"): it has no `programIndex` while its block's own sessions do.
    /// A block from before the index existed (no session has one) has no added sessions that can be told apart.
    var isAddedByLifter: Bool {
        programIndex == nil && insertedDeload != true && (meso?.sessions.contains { $0.programIndex != nil } ?? false)
    }

    /// The name the lifter gave a session they added, trimmed. Nil for a program session, an unnamed one, and an automatic
    /// "Extra Session N" (two of those share a label by accident, not because they are the same workout).
    var addedName: String? {
        guard let name = dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              !AddedSessionLabel.isAutomatic(name), isAddedByLifter else { return nil }
        return name
    }
}

/// Add Session's Repeat list: every named session the lifter added before, from every block, and a new session made from the latest
/// one. Reads finished sessions, writes only the new session.
enum AddedSessionRepeat {

    struct Option: Identifiable {
        let name: String
        /// The latest performed session with this name: the one that is copied.
        let source: Session
        var id: String { name }
        var date: Date { source.date }
        var exerciseCount: Int { source.items.count }
    }

    enum RepeatError: Error, Equatable { case dayTaken }

    /// Newest first, one per name. Only performed sessions (`Session.isPerformed`): one that was skipped or never trained is no template.
    static func options(in sessions: [Session]) -> [Option] {
        var seen = Set<String>()
        return sessions.filter(\.isPerformed).sorted { $0.date > $1.date }.compactMap { s in
            guard let name = s.addedName, seen.insert(name).inserted else { return nil }
            return Option(name: name, source: s)
        }
    }

    /// A day takes one session; a skipped one does not hold its day. Nor, in the active Flexible block, does a planned session nobody has
    /// started: the added one takes the day and the planned one stays next in line.
    static func isTaken(_ date: Date, by sessions: [Session], calendar: Calendar = .current) -> Bool {
        sessions.contains { $0.skippedAt == nil && calendar.isDate($0.date, inSameDayAs: date) && !givesUpItsDay($0) }
    }

    private static func givesUpItsDay(_ s: Session) -> Bool {
        ProgramOrder.applies(to: s) && s.meso?.status == .active && BlockReschedule.isUnstarted(s)
    }

    /// The new planned session: the source's lifts, order, prescribed sets, rep and effort targets and notes. When the source is the
    /// latest finished session of its name, a lift takes what the coach earned from it (the load its note names); otherwise, and where
    /// the coach names no load, the load last used for it on any day. No `programIndex`, like every added session. Nothing logged or
    /// rated on the source is copied.
    @discardableResult
    static func create(_ option: Option, on date: Date, week: Int, meso: MesoBlock?, in context: ModelContext) throws -> Session {
        let day = Calendar.current.startOfDay(for: date)
        let all = try context.fetch(FetchDescriptor<Session>())
        guard !isTaken(day, by: all) else { throw RepeatError.dayTaken }
        let custom = try context.fetch(FetchDescriptor<CustomExercise>())
        let profile = try context.fetch(FetchDescriptor<UserProfile>()).first

        let items = option.source.items.sorted { $0.order < $1.order }.map { src in
            copy(of: src, load: lastUsedLoad(for: src.exerciseId, in: all, profile: profile, customExercises: custom), inMaintenance: meso?.isMaintenance == true)
        }
        let session = Session(date: day, status: .planned, readinessStars: 0, sessionNotes: nil, weekIndex: week, dayLabel: option.name, items: items, completedAt: nil)
        session.meso = meso
        context.insert(session)
        let isLatest = !all.contains { $0.status == .completed && $0.addedName == option.name && $0.date > option.source.date }
        if isLatest { takeCoachResults(from: option.source, onto: session, in: context) }
        do { try context.save() } catch { context.rollback(); throw error }
        return session
    }

    /// Writes onto each copied lift the load the coach moved the source's item to, as carry-forward would write it. Every other lift
    /// keeps the load last used: a fixed-load lift, one the coach holds (at a cap too), and one it names no load for (pain, too few
    /// sets logged, bodyweight, a deload copy).
    private static func takeCoachResults(from source: Session, onto session: Session, in context: ModelContext) {
        let engine = PlanMemoryEngine(context: context)
        let inputs = engine.loadPolicyInputs()
        let all = (try? context.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)]))) ?? []
        let pairs = zip(source.items.sorted { $0.order < $1.order }, session.items.sorted { $0.order < $1.order })
        for (from, item) in pairs {
            // A fixed-load lift never takes a step.
            guard !UserProfile.isProgressionExempt(exerciseId: from.exerciseId, profile: inputs.profile) else { continue }
            let step = UserProfile.loadStep(for: from.exerciseId, profile: inputs.profile, unit: inputs.unit)
            /// The coach's load when it differs from the load it judged (the last of `rows`, on the lifter's grid): a hold does not.
            func moved(_ d: PlanMemoryEngine.PropagationDecision, from rows: [Int]) -> Double? {
                guard case .write(let load) = d, load > 0, let used = rows.map({ from.actualLoads[$0] }).last else { return nil }
                let grid = CoachingEngine.loadIncrement(for: from, base: used, minLoadIncrement: step, unit: inputs.unit)
                let judged = LoadBaseGrid.snap(used, base: UserProfile.loadBase(for: from.exerciseId, profile: inputs.profile), step: grid, unit: inputs.unit)
                return abs(load - judged) > 0.001 ? load : nil
            }
            // Nor does a lift the coach names as at its max: it would otherwise be handed the part of a step up to the max.
            if let cap = CoachingEngine.LoadCap.resolve(for: from, in: source, allSessions: all, profile: inputs.profile,
                                                        customExercises: inputs.customExercises),
               let read = CoachingEngine.recommend(
                for: from, minLoadIncrement: step, unit: inputs.unit, carryForwardTarget: .exists,
                priorExposureWasRIRHold: CoachingEngine.priorExposureWasRIRHold(for: from, in: source, allSessions: all, policy: .shipped),
                ratingsUninformative: CoachingEngine.lifterRatingsUninformative(asOf: source, allSessions: all, policy: .shipped),
                loadCap: cap, loadBase: UserProfile.loadBase(for: from.exerciseId, profile: inputs.profile)),
               read.message.contains(cap.message(streakHint: false, unit: inputs.unit)) { continue }
            let load = moved(engine.propagationDecision(
                sourceItem: from, targetItem: item, session: source, allSessions: all, activeMesoIDs: inputs.activeMesoIDs, loadIncrement: step,
                bodyWeight: inputs.bodyWeight, customExercises: inputs.customExercises, progressionEnabled: inputs.progressionEnabled,
                isProgressionExempt: false), from: CoachingEngine.countedSets(for: from, minLoadIncrement: step, unit: inputs.unit).rows)
            let top = item.hasTopSet ? moved(engine.topPropagationDecision(
                sourceItem: from, targetItem: item, session: source, allSessions: all, activeMesoIDs: inputs.activeMesoIDs, loadIncrement: step,
                bodyWeight: inputs.bodyWeight, customExercises: inputs.customExercises, progressionEnabled: inputs.progressionEnabled,
                isProgressionExempt: false), from: CoachingEngine.topWorkingIndices(for: from)) : nil
            guard load != nil || top != nil else { continue }
            PlanMemoryEngine.applyPropagatedLoad(load, top: top, to: item)
            PlanMemoryEngine.alignToBase(on: item, profile: inputs.profile, step: step, unit: inputs.unit)
            PlanMemoryEngine.enforceMax(on: item, profile: inputs.profile, customExercises: inputs.customExercises)
            item.loadEverWritten = true
        }
    }

    /// The working load lifted most recently, on any day of any block (deloads aside), within the lift's max. 0 for a bodyweight lift or
    /// one never loaded: the session screen then asks for a load, as for any new lift.
    static func lastUsedLoad(for exerciseId: String, in sessions: [Session], profile: UserProfile?, customExercises: [CustomExercise]) -> Double {
        guard !ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises),
              let load = SessionItemEditService.lastCompletedLoad(for: exerciseId, in: sessions) else { return 0 }
        return UserProfile.clampedLoad(load, exerciseId: exerciseId, profile: profile, customExercises: customExercises)
    }

    private static func copy(of src: SessionItem, load: Double, inMaintenance: Bool) -> SessionItem {
        let sets = max(1, src.effectivePrescribedSets)
        func rows(_ values: [Int], fallback: Int, isSet: (Int) -> Bool) -> [Int] {
            let v = src.backOffValues(values)
            return (0..<sets).map { v.indices.contains($0) && isSet(v[$0]) ? v[$0] : fallback }
        }
        let tops = src.topCount
        // The top set's own last load, scaled by nothing: what was lifted on the source, else what it planned.
        let lifted = src.topValues(src.actualLoads, fallback: 0), planned = src.topValues(src.plannedLoadsBySet, fallback: 0)
        let topLoads = (0..<tops).map { lifted[$0] > 0 ? lifted[$0] : planned[$0] }
        let item = SessionItem(
            order: src.order, exerciseId: src.exerciseId, exerciseNameSnapshot: src.exerciseNameSnapshot,
            targetReps: src.targetReps, targetSets: sets, targetRIR: src.targetRIR, suggestedLoad: load,
            // Added lifts are outside the A/B/C weeks; in a maintenance block every lift carries its deload tag (see `addExercise`).
            waveRaw: inMaintenance ? WaveType.deload.rawValue : nil, priorityRaw: src.priorityRaw,
            setMin: src.setMin, setMax: src.setMax, repMin: src.repMin, repMax: src.repMax,
            targetRIRMin: src.targetRIRMin, targetRIRMax: src.targetRIRMax, intensifierRaw: src.intensifierRaw,
            plannedRepsBySet: rows(src.plannedRepsBySet, fallback: src.targetReps) { $0 > 0 } + src.topValues(src.plannedRepsBySet, fallback: src.topRepMin ?? src.targetReps),
            plannedLoadsBySet: Array(repeating: load, count: sets) + topLoads,
            plannedRIRsBySet: rows(src.plannedRIRsBySet, fallback: src.targetRIR) { $0 >= 0 } + src.topValues(src.plannedRIRsBySet, fallback: src.topRIR ?? src.targetRIR)
        )
        if tops > 0 {
            item.setRolesBySet = SessionItem.roles(backOffs: sets, tops: tops)
            item.topRepMin = src.topRepMin; item.topRepMax = src.topRepMax; item.topRIR = src.topRIR
        }
        item.prescriptionNotes = src.prescriptionNotes
        item.intensifierNotes = src.intensifierNotes
        item.sessionNote = src.sessionNote
        if load > 0 { PlaceholderRefresh.clearStaleNoHistoryNote(item) }
        // The load comes from work the lifter did, not from block setup.
        item.loadEverWritten = load > 0
        return item
    }
}
