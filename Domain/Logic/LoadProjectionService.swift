// Domain/Logic/LoadProjectionService.swift
import Foundation
import SwiftData

// MARK: - Output Types

/// How the suggested load was derived — drives coaching message specificity.
enum LoadProjectionBasis {
    /// Load derived from best RIR-weighted e1RM within the current meso.
    case currentMesoPeak(e1rm: Double)
    /// Load derived from decay-weighted e1RM baseline across prior mesos.
    case crossMesoBaseline(e1rm: Double)
    /// Same-wave progression with consecutive clean sessions confirmed — increase earned.
    case consecutiveCleanProgression(sessions: Int)
    /// Same-wave progression — last session was clean but not yet confirmed over multiple sessions.
    case sameWaveProgression
    /// No usable history — load cannot be projected.
    case noHistory
}

struct LoadProjection {
    let suggestedLoad: Double
    let basis: LoadProjectionBasis
    /// Number of consecutive clean same-wave sessions detected. Used by coaching message.
    let consecutiveCleanCount: Int

    // MARK: - Data-provider surface (CUT 1, additive)
    //
    // project() computes these internally to DECIDE suggestedLoad, then discarded
    // them. They are surfaced here so a future single-authority CoachingEngine can
    // consume project() as a pure data provider without re-deriving them. Purely
    // additive: `suggestedLoad`/`basis`/`consecutiveCleanCount` are unchanged, and
    // no consumer reads these yet. Optional because not every return path computes
    // every field (e.g. the no-lastLoad exits run before `lastLoad` is resolved).
    /// e1RM-derived load floor at the target reps/RIR (rounded). May be 0 when no
    /// usable e1RM history exists. In scope at every non-nil return.
    let e1rmFloorLoad: Double?
    /// RIR-weighted peak e1RM within the current meso (no decay). May be 0.
    let peakE1RM: Double?
    /// Decay-weighted e1RM baseline across prior mesos. May be 0.
    let crossMesoE1RM: Double?
    /// Last same-wave working load used as the same-wave progression base. Nil on
    /// the early exits that return before a valid last load is resolved.
    let lastLoad: Double?
}

// MARK: - Service

/// Canonical load projection logic.
///
/// Single source of truth for computing the next suggested load for an exercise.
/// Used by both PlanMemoryEngine (automatic carry-forward) and Auto+ (manual refresh).
///
/// Decision hierarchy:
/// 1. Current meso peak e1RM (RIR-weighted, no decay) — reflects true current capacity
/// 2. Cross-meso decay-weighted e1RM baseline — longer-term context from prior mesos
/// 3. Same-wave progression with consecutive clean session tracking:
///    - 0 clean sessions → hold load
///    - 1 clean session → hold, note that one more earns the increase
///    - 2+ consecutive clean sessions → increase
/// 4. No history — returns nil
///
/// The higher of (1 or 2) vs (3) wins. Same-wave progression is never undercut by e1RM.
enum LoadProjectionService {

    // MARK: - Clean Session Evaluation (public — used by CoachingEngine call sites)

    /// Evaluate whether a single session item represents a clean performance.
    /// Clean = reps ≥ prescribedMin, RIR on target, no fatigue/pain flags,
    /// no compromising load override reason.
    static func isCleanSession(_ item: SessionItem, prescribedMin: Int, ratingsUninformative: Bool = false) -> Bool {
        if let reason = item.loadOverrideReason {
            switch reason {
            case .jointTenderness, .generalFatigue: return false
            case .equipmentConstraint, .deliberateDeload: break
            }
        }

        let hasFatigue = item.setFeedbackBySet.contains {
            SetFeedback.holdsLoad(raw: $0) || $0 == SetFeedback.pain.rawValue
        }
        if hasFatigue { return false }

        // Back-off rows only: a top set has its own (lower) rep range and RIR target, so it must
        // not satisfy or fail the back-off prescription. No top set = every row, as before.
        let bestReps = item.actualReps.enumerated()
            .filter { !item.isTopRow($0.offset) && $0.element > 0 }
            .map(\.element).max() ?? 0
        guard bestReps >= prescribedMin else { return false }

        let validRIRs = (0..<item.actualRIRs.count).compactMap { idx -> Int? in
            guard !item.isTopRow(idx), idx < item.actualLoads.count, item.actualLoads[idx] > 0 else { return nil }
            return ratingsUninformative ? nil : RIREntry.decisionRIR(item, at: idx)   // recorded, compound lifts only
        }
        if !validRIRs.isEmpty {
            let avgRIR = Double(validRIRs.reduce(0, +)) / Double(validRIRs.count)
            if avgRIR < Double(item.targetRIR) - 0.5 { return false }
        }
        return true
    }

    // MARK: - One fixed reading order

    // A fetch without a sort, and `Session.items`, come back in no set order: without these the same history could give two answers.

    /// Oldest first; sessions on the same date by when they were finished, then week, day and id.
    static func inHistoryOrder(_ sessions: [Session]) -> [Session] {
        sessions.sorted { a, b in
            if a.date != b.date { return a.date < b.date }     // the rest is read only for two sessions at the same moment
            return (a.completedAt ?? .distantPast, a.weekIndex, a.dayLabel ?? "", a.id?.uuidString ?? "")
                < (b.completedAt ?? .distantPast, b.weekIndex, b.dayLabel ?? "", b.id?.uuidString ?? "")
        }
    }

    /// Each lift's sessions out of one set of sessions, found in one reading of their items and kept for every lift asked after.
    /// A projection or a clean count reads nothing but the sessions that hold its lift, so it gives the same answer from these.
    /// For one pass over the history: which lifts a session holds must not change while it is kept.
    final class LiftSessions {
        private let all: [Session]
        private var byLift: [String: [Session]]?

        init(_ sessions: [Session]) { all = sessions }

        func holding(_ exerciseId: String) -> [Session] {
            if byLift == nil {
#if DEBUG
                WorkCounter.liftIndexings += 1
#endif
                var found: [String: [Session]] = [:]
                for s in all {
                    for lift in Set(s.items.map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) }) { found[lift, default: []].append(s) }
                }
                byLift = found
            }
            return byLift?[ExerciseCatalog.canonicalExerciseId(for: exerciseId)] ?? []
        }
    }

    /// The session's entry for this lift (the first in the session's order when it holds two). Its week letter is the session's, for this lift.
    static func entry(of canonicalId: String, in session: Session) -> SessionItem? {
        session.items
            .filter { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonicalId }
            .min { ($0.order, $0.id?.uuidString ?? "") < ($1.order, $1.id?.uuidString ?? "") }
    }

    /// Compute consecutive clean same-wave sessions for an exercise.
    /// Lightweight — used by CoachingEngine at call sites without needing full projection.
    static func consecutiveCleanCount(
        exerciseId: String,
        waveRaw: String?,
        repMin: Int,
        allSessions: [Session],
        referenceDate: Date = Date(),
        ratingsUninformative: Bool = false
    ) -> Int {
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let today = Calendar.current.startOfDay(for: referenceDate)

        let sessionsWithWork = inHistoryOrder(allSessions)
            .filter { Calendar.current.startOfDay(for: $0.date) < today }
            .filter { s in
                s.items.contains { item in
                    ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) == canonicalId &&
                    item.actualLoads.contains { $0 > 0 }
                }
            }

        let sameWaveSessions: [Session] = {
            guard let wave = waveRaw?.lowercased(), !wave.isEmpty else { return sessionsWithWork }
            let filtered = sessionsWithWork.filter { s in
                entry(of: canonicalId, in: s)?.waveRaw?.lowercased() == wave
            }
            return filtered.isEmpty ? sessionsWithWork : filtered
        }()

        var count = 0
        for session in sameWaveSessions.suffix(3).reversed() {
            guard let item = entry(of: canonicalId, in: session) else { break }
            if isCleanSession(item, prescribedMin: repMin, ratingsUninformative: ratingsUninformative) {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    // MARK: - Full Projection

    static func project(
        exerciseId: String,
        targetReps: Int,
        targetRIR: Int,
        repMin: Int,
        repMax: Int,
        currentWaveRaw: String?,
        allSessions: [Session],
        activeMesoSessionIDs: Set<PersistentIdentifier>,
        loadIncrement: Double = 2.5,
        unit: LoadUnit = .lb,
        referenceDate: Date = Date(),
        bodyWeight: Double? = nil,
        customExercises: [CustomExercise] = [],
        ratingsUninformative: Bool = false
    ) -> LoadProjection? {

        // Defense in depth: maintenance/deload items hold their load — never
        // progress them, regardless of caller. PlanMemoryEngine already guards
        // this before calling project(), but this protects every other caller too.
        if currentWaveRaw?.lowercased() == "deload" { return nil }

        // FIX B — Bodyweight exercises get NO numeric load suggestion. Their sets are
        // logged with actualLoad == 0, which makes both sub-paths below misfire:
        //  (a) the e1RM builder substitutes bodyWeight for the missing load (treating
        //      bodyweight as if it were external plate), and
        //  (b) the same-wave path reads a phantom from plannedLoadsBySet/suggestedLoad
        //      and steps it every "clean" session (isCleanSession skips RIR when
        //      actualLoads == 0, so BW sessions always count as clean).
        // Returning nil keeps suggestedLoad/plannedLoadsBySet at 0 so the plan pill
        // renders "BW". Mirrors CoachingEngine.recommend, which already returns nil for
        // BW (its working-set filter requires load > 0). Uses the customExercises-aware
        // overload — as the same-wave fallback at line ~261 does — so custom BW
        // exercises are covered too. Loaded exercises are unaffected.
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises) {
            return nil
        }

        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let today = Calendar.current.startOfDay(for: referenceDate)
        let effectiveTargetReps = targetReps > 0 ? targetReps : (repMin + repMax) / 2

        // MARK: - Build RIR-weighted e1RM candidates (exclude today)

        typealias E1RMCandidate = (e1rm: Double, date: Date, sessionID: PersistentIdentifier)

        let allCandidates: [E1RMCandidate] = inHistoryOrder(allSessions)
            .filter { Calendar.current.startOfDay(for: $0.date) < today }
            .compactMap { s -> E1RMCandidate? in
                guard let item = entry(of: canonicalId, in: s) else { return nil }

                if let reason = item.loadOverrideReason {
                    switch reason {
                    case .jointTenderness, .generalFatigue:
                        return nil
                    case .equipmentConstraint, .deliberateDeload:
                        guard item.suggestedLoad > 0 else { return nil }
                        let proxyReps = item.targetReps > 0 ? item.targetReps : 8
                        let proxyE1RM = E1RMCalculator.e1RM(load: item.suggestedLoad, reps: proxyReps)
                        guard proxyE1RM > 0 else { return nil }
                        return (e1rm: proxyE1RM, date: s.date, sessionID: s.persistentModelID)
                    }
                }

                let setCount = min(item.actualLoads.count, item.actualReps.count)
                guard setCount > 0 else { return nil }

                let sets: [(load: Double, reps: Int, actualRIR: Int)] = (0..<setCount).compactMap { idx in
                    let reps = item.actualReps[idx]
                    let load = E1RMCalculator.effectiveLoad(
                        actualLoad: item.actualLoads[idx],
                        exerciseId: item.exerciseId,
                        bodyWeight: bodyWeight
                    )
                    guard load > 0, reps > 0 else { return nil }
                    let rir = ratingsUninformative ? item.targetRIR : (RIREntry.recorded(item, at: idx) ?? item.targetRIR)
                    return (load: load, reps: reps, actualRIR: rir)
                }

                let sessionTargetRIR = item.targetRIR > 0 ? item.targetRIR : 2
                let weightedE1RM = E1RMCalculator.rirWeightedE1RM(from: sets, targetRIR: sessionTargetRIR)
                guard weightedE1RM > 0 else { return nil }
                return (e1rm: weightedE1RM, date: s.date, sessionID: s.persistentModelID)
            }

        guard !allCandidates.isEmpty else { return nil }

        // MARK: - Current meso peak (no decay)

        let currentMesoCandidates = allCandidates.filter { activeMesoSessionIDs.contains($0.sessionID) }
        let currentMesoPeakE1RM: Double = currentMesoCandidates.map { $0.e1rm }.max() ?? 0

        // MARK: - Cross-meso decay-weighted baseline

        let crossMesoCandidates = allCandidates
            .filter { !activeMesoSessionIDs.contains($0.sessionID) }
        let crossMesoE1RM = E1RMCalculator.decayWeightedE1RM(
            from: crossMesoCandidates.map { ($0.e1rm, $0.date) },
            referenceDate: referenceDate
        )

        let bestE1RM = max(currentMesoPeakE1RM, crossMesoE1RM)
        let e1rmBasis: LoadProjectionBasis = currentMesoPeakE1RM >= crossMesoE1RM
            ? .currentMesoPeak(e1rm: currentMesoPeakE1RM)
            : .crossMesoBaseline(e1rm: crossMesoE1RM)

        let e1rmFloorLoad: Double = {
            guard bestE1RM > 0 else { return 0 }
            let raw = E1RMCalculator.load(for: bestE1RM, reps: effectiveTargetReps, targetRIR: targetRIR)
            return E1RMCalculator.rounded(raw, increment: loadIncrement, unit: unit)
        }()

        // MARK: - Same-wave sessions with consecutive clean tracking

        let sessionsWithWork = inHistoryOrder(allSessions)
            .filter { Calendar.current.startOfDay(for: $0.date) < today }
            .filter { s in
                s.items.contains { item in
                    ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) == canonicalId &&
                    (item.actualLoads.contains { $0 > 0 } || item.actualReps.contains { $0 > 0 })
                }
            }

        let sameWaveSessions: [Session] = {
            guard let wave = currentWaveRaw?.lowercased(), !wave.isEmpty else { return [] }
            return sessionsWithWork.filter { s in
                entry(of: canonicalId, in: s)?.waveRaw?.lowercased() == wave
            }
        }()

        let candidateSessions = sameWaveSessions.isEmpty ? sessionsWithWork : sameWaveSessions

        guard let lastSession = candidateSessions.last,
              let lastItem = entry(of: canonicalId, in: lastSession) else {
            if e1rmFloorLoad > 0 {
                return LoadProjection(
                    suggestedLoad: e1rmFloorLoad,
                    basis: e1rmBasis,
                    consecutiveCleanCount: 0,
                    e1rmFloorLoad: e1rmFloorLoad,
                    peakE1RM: currentMesoPeakE1RM,
                    crossMesoE1RM: crossMesoE1RM,
                    lastLoad: nil // no candidate session → lastLoad not yet resolved
                )
            }
            return nil
        }

        let setCount = max(1, lastItem.targetSets)
        let lastLoad: Double = {
            let actuals = Array(lastItem.actualLoads.prefix(setCount)).filter { $0 > 0 }
            if let first = actuals.first { return first }
            let planned = Array(lastItem.plannedLoadsBySet.prefix(setCount)).filter { $0 > 0 }
            if let first = planned.first { return first }
            if lastItem.suggestedLoad > 0 { return lastItem.suggestedLoad }
            // No load anywhere — fall back to bodyweight as the floor for BW exercises
            // instead of bailing with nil below.
            if ExerciseCatalog.isBodyweight(exerciseId: lastItem.exerciseId, customExercises: customExercises), let bw = bodyWeight, bw > 0 {
                return bw
            }
            return 0
        }()
        guard lastLoad > 0 else {
            if e1rmFloorLoad > 0 {
                return LoadProjection(
                    suggestedLoad: e1rmFloorLoad,
                    basis: e1rmBasis,
                    consecutiveCleanCount: 0,
                    e1rmFloorLoad: e1rmFloorLoad,
                    peakE1RM: currentMesoPeakE1RM,
                    crossMesoE1RM: crossMesoE1RM,
                    lastLoad: nil // guard failed: lastLoad <= 0, no valid base load
                )
            }
            return nil
        }

        let prescribedMin = lastItem.repMin ?? repMin

        // Count consecutive clean sessions using the promoted static method
        let recentSameWave = Array(candidateSessions.suffix(3))
        var consecutiveClean = 0
        for session in recentSameWave.reversed() {
            guard let item = entry(of: canonicalId, in: session) else { break }
            if isCleanSession(item, prescribedMin: prescribedMin, ratingsUninformative: ratingsUninformative) {
                consecutiveClean += 1
            } else {
                break
            }
        }

        // Same-wave load decision based on consecutive clean count
        var repsBySet: [Int] = []
        for idx in 0..<setCount {
            let actual = idx < lastItem.actualReps.count ? lastItem.actualReps[idx] : 0
            if actual > 0 { repsBySet.append(actual); continue }
            let planned = idx < lastItem.plannedRepsBySet.count ? lastItem.plannedRepsBySet[idx] : 0
            if planned > 0 { repsBySet.append(planned); continue }
            repsBySet.append(lastItem.targetReps)
        }

        let missesCount = repsBySet.filter { $0 < (prescribedMin - 1) }.count
        let tooMuchFatigue = missesCount >= 2

        // Detect if the last session was performed with more in the tank than planned.
        // avgRIR > targetRIR means the lifter had extra reserve — a stronger signal
        // to increase than hitting target exactly. One clean session is sufficient.
        let lastValidRIRs = (0..<lastItem.actualRIRs.count).compactMap { idx -> Int? in
            guard idx < lastItem.actualLoads.count, lastItem.actualLoads[idx] > 0 else { return nil }
            return ratingsUninformative ? nil : RIREntry.decisionRIR(lastItem, at: idx)
        }
        let lastAvgRIR = lastValidRIRs.isEmpty ? Double(lastItem.targetRIR) :
            Double(lastValidRIRs.reduce(0, +)) / Double(lastValidRIRs.count)
        let hadExtraReserve = lastAvgRIR > Double(lastItem.targetRIR) + 0.5

        // `loadIncrement` is in `unit`; loads are stored lb, so a step added to a load is converted first.
        let stepLb = UnitAwareRounding.stepLb(loadIncrement, unit: unit)
        func snap(_ lb: Double) -> Double { UnitAwareRounding.round(lb, increment: loadIncrement, unit: unit) }
        let sameWaveLoad: Double = {
            if tooMuchFatigue {
                return snap(lastLoad * 0.95)
            }
            // Extra reserve last session (actual RIR well above target) + clean = increase now.
            // Standard path requires 2 consecutive clean sessions.
            if consecutiveClean >= 1 && hadExtraReserve {
                return snap(lastLoad + stepLb)
            }
            if consecutiveClean >= 2 {
                return snap(lastLoad + stepLb)
            }
            return snap(lastLoad)
        }()

        let sameWaveBasis: LoadProjectionBasis = (consecutiveClean >= 2 || (consecutiveClean >= 1 && hadExtraReserve))
            ? .consecutiveCleanProgression(sessions: consecutiveClean)
            : .sameWaveProgression

        // MARK: - Final decision

        if e1rmFloorLoad > 0 && e1rmFloorLoad >= sameWaveLoad {
            return LoadProjection(
                suggestedLoad: e1rmFloorLoad,
                basis: e1rmBasis,
                consecutiveCleanCount: consecutiveClean,
                e1rmFloorLoad: e1rmFloorLoad,
                peakE1RM: currentMesoPeakE1RM,
                crossMesoE1RM: crossMesoE1RM,
                lastLoad: lastLoad
            )
        }

        if sameWaveLoad > 0 {
            return LoadProjection(
                suggestedLoad: sameWaveLoad,
                basis: sameWaveBasis,
                consecutiveCleanCount: consecutiveClean,
                e1rmFloorLoad: e1rmFloorLoad,
                peakE1RM: currentMesoPeakE1RM,
                crossMesoE1RM: crossMesoE1RM,
                lastLoad: lastLoad
            )
        }

        return nil
    }

    // MARK: - Active Meso Helper

    static func activeMesoSessionIDs(from context: ModelContext, now: Date = Date()) -> Set<PersistentIdentifier> {
        let descriptor = FetchDescriptor<MesoBlock>()
        let blocks = (try? context.fetch(descriptor)) ?? []
        let active = blocks.first { $0.status == .active }
        guard let activeSessions = active?.sessions else { return [] }

        // Cap to sessions from the last 4 weeks only.
        // A single meso can span 10+ weeks — treating all of them as "current"
        // means the peak e1RM is taken from the wrong wave or an early week,
        // producing load suggestions that don't reflect current capacity.
        let cutoff = now.addingTimeInterval(-28 * 86400)
        let recent = activeSessions.filter { $0.date >= cutoff }

        // If nothing in the last 4 weeks (e.g. fresh restore, gap in training),
        // fall back to the most recent 2 sessions so projection still works.
        if recent.isEmpty {
            let sorted = activeSessions.sorted { $0.date > $1.date }
            return Set(sorted.prefix(2).map { $0.persistentModelID })
        }

        return Set(recent.map { $0.persistentModelID })
    }

    // MARK: - Last working load

    /// The one "last working load" of a lift, for swap and "Add exercise": the last counted working set (a back-off row that is not a
    /// warm-up, skipped, rest-pause or drop set) of the most recent session that was finished and counts as performance. A reduced
    /// session, a deload week (the deload tag, or an inserted one) and a maintenance block never count: they are lighter on purpose.
    /// A plan (`suggestedLoad`) is never read. A same-wave session is preferred; else the latest of any wave.
    /// Only sessions dated before `currentSession` are read. 0 when there is none, so the Load field asks.
    ///
    /// Not what the coach's decision reads: that is `project`'s own history.
    static func lastKnownLoad(
        for exerciseId: String,
        currentSession: Session,
        context: ModelContext,
        customExercises: [CustomExercise] = []
    ) -> Double {
        lastWorkingLoad(for: exerciseId, currentSession: currentSession, context: context, customExercises: customExercises)?.load ?? 0
    }

    /// `lastKnownLoad` with the session it came from.
    static func lastWorkingLoad(
        for exerciseId: String,
        currentSession: Session,
        context: ModelContext,
        customExercises: [CustomExercise] = []
    ) -> (load: Double, session: Session)? {
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises) {
            return nil
        }
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let descriptor = FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .reverse)])
        guard let fetched = try? context.fetch(descriptor) else { return nil }
        let sessions = fetched.filter {
            $0.status == .completed && $0.countsAsPerformance && $0.insertedDeload != true && $0.meso?.isMaintenance != true
                && $0.date < currentSession.date && $0.persistentModelID != currentSession.persistentModelID
        }
        func wave(_ i: SessionItem) -> String { i.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" }
        func load(in s: Session, wave wanted: String?) -> Double? {
            for item in s.items.sorted(by: { $0.order < $1.order })
            where ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) == canonical && wave(item) != "deload"
                && (wanted == nil || wave(item) == wanted) {
                if let row = WorkingSetFilter.workingRows(of: item, role: .backOff).last { return row.load }
            }
            return nil
        }
        // Pass 1: the same wave as the session being trained.
        if let current = currentSession.items.sorted(by: { $0.order < $1.order }).map(wave).first(where: { !$0.isEmpty }) {
            for s in sessions { if let l = load(in: s, wave: current) { return (l, s) } }
        }
        // Pass 2: any wave.
        for s in sessions { if let l = load(in: s, wave: nil) { return (l, s) } }
        return nil
    }
}

// MARK: - Last same-letter performance (read-only display lookup)

/// What the lifter did the last time this lift appeared in the SAME wave letter, in the SAME
/// block, on the SAME day slot. Progression is judged reps-first against that exposure, so Today
/// shows it ("Last A: 315 x 5, 6, 5, 5"). Pure: takes already-fetched sessions, writes nothing.
///
/// Unlike `LoadProjectionService.sameWaveSessions` (neither block- nor day-scoped) this is scoped
/// the way `PlanMemoryEngine.nextTargetItem` anchors loads: persistent meso id + trimmed dayLabel +
/// the MATCHED item's own wave + canonical exerciseId.
struct LastLetterPerformance: Equatable {
    struct SetEntry: Equatable {
        let reps: Int
        let load: Double
    }

    /// Lowercased wave letter ("a", "b", "c").
    let waveRaw: String
    let date: Date
    let weekIndex: Int
    let sets: [SetEntry]
    /// Bodyweight lifts show reps only.
    let isBodyweight: Bool

    var letter: String { waveRaw.uppercased() }

    /// "Last A: 315 x 5, 6, 5, 5" — consecutive sets at one load are grouped, a new group starts
    /// when the load changes ("Last B: 290 x 8, 7, 6 · 315 x 5"); bodyweight: "Last A: 5, 5, 5, 5 reps".
    var caption: String { caption(unit: .lb) }

    func caption(unit: LoadUnit) -> String {
        "Last \(letter): \(Self.body(sets: sets, isBodyweight: isBodyweight, unit: unit, repSeparator: ", "))"
    }

    /// The set text both the card caption and the recap comparison show: "315 x 5, 6, 5, 5", a load change starts a new group
    /// ("290 x 8, 7, 6 · 315 x 5"), bodyweight "5, 5, 5, 5 reps". One function, so the two can never disagree.
    static func body(sets: [SetEntry], isBodyweight: Bool, unit: LoadUnit, repSeparator: String, loadSeparator: String = " x ") -> String {
        if isBodyweight {
            return "\(sets.map { String($0.reps) }.joined(separator: repSeparator)) reps"
        }
        var groups: [(load: Double, reps: [Int])] = []
        for s in sets {
            if let last = groups.last, last.load == s.load {
                groups[groups.count - 1].reps.append(s.reps)
            } else {
                groups.append((s.load, [s.reps]))
            }
        }
        return groups
            .map { "\(formatLoad($0.load, unit: unit))\(loadSeparator)\($0.reps.map(String.init).joined(separator: repSeparator))" }
            .joined(separator: " · ")
    }

    private static func formatLoad(_ v: Double, unit: LoadUnit) -> String {
        LoadFormatter(unit: unit).number(v)
    }
}

enum LastSameLetterPerformance {

    /// The one slot filter: performed (completed with a logged set), not `session` itself, earlier, same block, same trimmed dayLabel. A named session
    /// the lifter added (`Session.addedName`) belongs to no block's program, so it also matches its namesake in any earlier block. The card line (`find`)
    /// and the recap comparison (`lastSession`) both use it.
    static func isEarlierCompletedSameSlot(_ candidate: Session, of session: Session, mesoID: PersistentIdentifier?, day: String) -> Bool {
        candidate.persistentModelID != session.persistentModelID
            && candidate.date < session.date
            && isSameSlot(candidate, as: session, mesoID: mesoID, day: day)
            && candidate.countsAsPerformance
            && candidate.isPerformed        // last: it reads the session's items
    }

    private static func isSameSlot(_ candidate: Session, as session: Session, mesoID: PersistentIdentifier?, day: String) -> Bool {
        (candidate.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == day
            && (candidate.meso?.persistentModelID == mesoID || (session.addedName == day && candidate.addedName == day))
    }

    /// Every session that can come before `session`, the nearest first. Fixed days: by date. A Flexible block: by program order.
    private static func earlier(than session: Session, in allSessions: [Session]) -> [Session] {
        ProgramOrder.sources(before: session, in: allSessions).filter { $0.persistentModelID != session.persistentModelID }
    }

    private static func letter(of item: SessionItem) -> String {
        (item.waveRaw ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// The wave letter a session is "in": the first non-deload letter on its items (what the Today header shows). Nil = waveless.
    static func sessionWave(of session: Session) -> String? {
        for item in session.items {
            if let w = item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased(), !w.isEmpty, w != "deload" { return w }
        }
        return nil
    }

    /// The most recent earlier completed session in the same slot (block + dayLabel) that ran the same wave letter on at least one item
    /// (waveless session: any same-slot session). Same filter as `find`; a maintenance block has no wave letters, so it falls to the
    /// waveless rule. Nil when nothing matches.
    static func lastSession(for session: Session, allSessions: [Session]) -> (session: Session, wave: String?)? {
        let day = (session.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !day.isEmpty else { return nil }
        let wave = sessionWave(of: session)
        let mesoID = session.meso?.persistentModelID
        var best: Session?
        for candidate in allSessions where isEarlierCompletedSameSlot(candidate, of: session, mesoID: mesoID, day: day) {
            if let wave, !candidate.items.contains(where: { $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == wave }) { continue }
            if let b = best, b.date >= candidate.date { continue }
            best = candidate
        }
        return best.map { ($0, wave) }
    }

    /// The most recent EARLIER completed exposure of `item` (in `session`) with the same meso,
    /// trimmed dayLabel, wave letter on the matched item, and canonical exerciseId. Nil when the
    /// item has no wave (or is a deload), the block is a maintenance block, or there is no prior
    /// exposure with logged working sets.
    static func find(
        for item: SessionItem,
        in session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = []
    ) -> LastLetterPerformance? {
        guard let last = lastExposure(for: item, in: session, allSessions: allSessions, customExercises: customExercises) else { return nil }
        return LastLetterPerformance(
            waveRaw: last.wave, date: last.session.date, weekIndex: last.session.weekIndex,
            sets: last.sets, isBodyweight: ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)
        )
    }

    /// The exposure `find` describes, with the matched item itself (per-set reps AND loads by row): the most recent earlier completed
    /// same-slot session whose matched item (same canonical exercise, same wave letter) has logged working sets. One matcher for the
    /// "Last A:" caption and the overload aim, so they can never name different sessions.
    static func lastExposure(
        for item: SessionItem,
        in session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = [],
        nearestFirst: [Session]? = nil
    ) -> (session: Session, item: SessionItem, wave: String, sets: [LastLetterPerformance.SetEntry])? {
        guard let wave = item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased(),
              !wave.isEmpty, wave != "deload" else { return nil }
        guard let meso = session.meso, !meso.isMaintenance else { return nil }
        let mesoID = meso.persistentModelID
        let day = (session.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !day.isEmpty else { return nil }
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
        let isBodyweight = ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)

        for candidate in nearestFirst ?? earlier(than: session, in: allSessions) {
            guard isSameSlot(candidate, as: session, mesoID: mesoID, day: day),
                  candidate.countsAsPerformance, candidate.isPerformed else { continue }
            // The MATCHED item's own wave decides — never the session's first item.
            for candidateItem in candidate.items {
                guard ExerciseCatalog.canonicalExerciseId(for: candidateItem.exerciseId) == canonicalId,
                      letter(of: candidateItem) == wave
                else { continue }
                let sets = workingSets(of: candidateItem, isBodyweight: isBodyweight)
                guard !sets.isEmpty else { continue }
                return (candidate, candidateItem, wave, sets)
            }
        }
        return nil
    }


    /// Logged working sets in set order: reps > 0, and load > 0 unless bodyweight (zero-rep padding
    /// rows are ignored). A 4-row top-set pattern (290, 290, 290, 315) is kept as logged.
    static func workingSets(of item: SessionItem, isBodyweight: Bool) -> [LastLetterPerformance.SetEntry] {
        let n = min(item.actualReps.count, item.actualLoads.count)
        return (0..<n).compactMap { i in
            let reps = item.actualReps[i], load = item.actualLoads[i]
            guard reps > 0, isBodyweight || load > 0 else { return nil }
            return .init(reps: reps, load: isBodyweight ? 0 : load)
        }
    }

    /// What `last(for:)` found.
    enum LastFound {
        /// This block, this program day. `letter` names it on the card: the item's own, or nil for a lift with no letter.
        case thisDay(letter: String?, entries: [SessionItem])
        /// The item's own letter, on the same day name in an earlier block.
        case earlierBlock(Session, letter: String, entries: [SessionItem])
        /// The item's letter has never been done: what this day of this block did instead. `letter` nil = none on it.
        case otherLetter(own: String, letter: String?, entries: [SessionItem])
        case elsewhere(Session, entries: [SessionItem])
    }

    /// Every entry of one lift in a session that has counted sets and passes `matching` on its letter, in row order: a session can
    /// list a lift more than once, and the database returns them in no set order.
    static func entries(of canonicalId: String, in session: Session, isBodyweight: Bool, matching: (String) -> Bool) -> [SessionItem] {
        session.items
            .filter { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonicalId && matching(letter(of: $0))
                && !workingSets(of: $0, isBodyweight: isBodyweight).isEmpty }
            .sorted { ($0.order, $0.id?.uuidString ?? "") < ($1.order, $1.id?.uuidString ?? "") }
    }

    /// The one "last time" lookup, for the card's line and the bodyweight coach line: the first of these that finds anything.
    /// A lift with a week letter:
    ///  1. That letter, this program day, this block (`lastExposure`).
    ///  2. That letter, the same day name in an earlier block, the most recent.
    ///  3. Only if the letter has never been done anywhere: this program day of this block, whatever it was done as.
    ///  4. The last performance anywhere.
    /// A lift with no letter: this program day of this block, then anywhere.
    /// `likeForLike` stops before 3 and 4 (before "anywhere" with no letter): nothing but the same letter and day name is compared.
    /// Nothing for a deload item or a maintenance block, and reduced sessions and deload work are never "last".
    static func last(
        for item: SessionItem,
        in session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = [],
        nearestFirst: [Session]? = nil,
        likeForLike: Bool
    ) -> LastFound? {
        let wave = letter(of: item)
        guard wave != "deload", session.meso?.isMaintenance != true else { return nil }
        let isBodyweight = ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)
        let before = nearestFirst ?? earlier(than: session, in: allSessions)
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
        if !wave.isEmpty, let last = lastExposure(for: item, in: session, allSessions: allSessions, customExercises: customExercises,
                                                  nearestFirst: before) {
            return .thisDay(letter: wave.uppercased(),
                            entries: entries(of: canonicalId, in: last.session, isBodyweight: isBodyweight) { $0 == wave })
        }

        let day = (session.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let mesoID = session.meso?.persistentModelID
        var letterEverDone = false
        var onThisDay: [SessionItem]?
        var anywhere: LastFound?
        for candidate in before where candidate.countsAsPerformance {
            let sameDay = !day.isEmpty && isSameSlot(candidate, as: session, mesoID: mesoID, day: day)
            let sameNameEarlier = !sameDay && !day.isEmpty
                && (candidate.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == day
            // The day tests come first: what follows reads the session's items.
            if likeForLike, wave.isEmpty ? !sameDay : !sameNameEarlier { continue }
            if wave.isEmpty, !sameDay, anywhere != nil { continue }
            if !wave.isEmpty, !sameNameEarlier, anywhere != nil, letterEverDone { continue }
            guard candidate.isPerformed else { continue }
            let done = entries(of: canonicalId, in: candidate, isBodyweight: isBodyweight) { $0 != "deload" }
            guard !done.isEmpty else { continue }

            if wave.isEmpty {
                if sameDay { return .thisDay(letter: nil, entries: done) }
            } else {
                let own = done.filter { letter(of: $0) == wave }
                if !own.isEmpty {
                    if sameNameEarlier { return .earlierBlock(candidate, letter: wave.uppercased(), entries: own) }
                    letterEverDone = true
                }
                if likeForLike { continue }
                if sameDay, onThisDay == nil { onThisDay = done }
            }
            if anywhere == nil { anywhere = .elsewhere(candidate, entries: done) }
        }
        if !wave.isEmpty, !letterEverDone, let other = onThisDay {
            let named = other.map { letter(of: $0) }.first { !$0.isEmpty }
            return .otherLetter(own: wave.uppercased(), letter: named?.uppercased(), entries: other)
        }
        return anywhere
    }

    /// The card's "Last" line for one item: "Last B: …", "Last B (Dec 20): …" from an earlier block, "No B week yet. Last A: …",
    /// else "Last (Lower A, Dec 21): …", with ", A week" added when what it shows was done on a week letter that is not the
    /// item's. A lift with no letter: "Last: …" or the last of those.
    static func line(
        for item: SessionItem,
        in session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = [],
        unit: LoadUnit = .lb,
        nearestFirst: [Session]? = nil
    ) -> String? {
        guard let found = last(for: item, in: session, allSessions: allSessions, customExercises: customExercises,
                               nearestFirst: nearestFirst, likeForLike: false) else { return nil }
        let isBodyweight = ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)
        /// Each entry in its own format, joined with "; ". One of several entries of a bodyweight lift shows the load it was
        /// recorded with.
        func text(_ entries: [SessionItem]) -> String {
            entries.map { entry in
                let sets = workingSets(of: entry, isBodyweight: isBodyweight)
                let weighted = workingSets(of: entry, isBodyweight: false)
                let showsLoad = !isBodyweight || (entries.count > 1 && weighted.count == sets.count)
                return LastLetterPerformance.body(sets: showsLoad ? weighted : sets, isBodyweight: !showsLoad, unit: unit,
                                                  repSeparator: ", ")
            }.joined(separator: "; ")
        }
        func day(_ other: Session) -> String {
            let date = DateFormatter(); date.locale = Locale(identifier: "en_US_POSIX"); date.dateFormat = "MMM d"
            return date.string(from: other.date)
        }
        func named(_ letter: String?) -> String { letter.map { " " + $0 } ?? "" }
        switch found {
        case .thisDay(let letter, let entries):
            return "Last\(named(letter)): \(text(entries))"
        case .earlierBlock(let other, let letter, let entries):
            return "Last \(letter) (\(day(other))): \(text(entries))"
        case .otherLetter(let own, let letter, let entries):
            return "No \(own) week yet. Last\(named(letter)): \(text(entries))"
        case .elsewhere(let other, let entries):
            let name = (other.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let own = letter(of: item)
            let theirs = entries.map { letter(of: $0) }.first { !$0.isEmpty && $0 != own }.map { "\($0.uppercased()) week" }
            let place = [name, day(other), theirs ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
            return "Last (\(place)): \(text(entries))"
        }
    }

    /// Captions for every item of `session`, keyed by exerciseId (first item wins). Call once when
    /// the screen loads.
    static func captions(
        for session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = [],
        unit: LoadUnit = .lb
    ) -> [String: String] {
        var out: [String: String] = [:]
        let before = earlier(than: session, in: allSessions)      // put in order once for all the items
        for item in session.items.sorted(by: { ($0.order, $0.id?.uuidString ?? "") < ($1.order, $1.id?.uuidString ?? "") })
        where out[item.exerciseId] == nil {
            out[item.exerciseId] = line(for: item, in: session, allSessions: allSessions, customExercises: customExercises,
                                        unit: unit, nearestFirst: before)
        }
        return out
    }
}

// MARK: - History seed load (completed-only, canonical)

/// A starting load for an exercise the lifter is about to run, derived from what they actually
/// lifted — never from what was planned.
///
/// This is the seed used when an item is swapped to a different exercise: it reads only
/// `.completed` sessions and only the `actual*` arrays, so planned/future sessions and their
/// `suggestedLoad` can never feed it (unlike `LoadProjectionService.lastKnownLoad`, which
/// falls back to planned loads). Matching is by canonical exerciseId.
///
/// Math: per set, e1RM from the logged load at reps + logged RIR (clamped 0...4, missing = 0 —
/// reps left in the tank were capacity), best set per session, decay-weighted across sessions,
/// inverse Epley at the prescription's reps and RIR, rounded DOWN to the user's increment (the same
/// `E1RMCalculator` path `ProgramGenerator.anchorLoadsForNewMeso` uses, plus the RIR credit).
///
/// Excluded as non-representative: items on a "deload" wave (which also covers maintenance
/// blocks), sets logged as rest-pause, drop or skipped, and sets under half of that session's
/// heaviest qualifying set for the exercise (warm-ups).
enum HistorySeedLoad {

    /// Floors to the increment: a starting load is never meaningfully above what history supports. The epsilon
    /// keeps a value that is a whole increment up to float noise (99.99999999 at 2.5) from dropping a step.
    ///
    /// A near miss rounds UP: when the computed load is less than `nearMissIncrementFraction` of an increment
    /// short of the next increment, the next increment is the seed (319.2 at 5 -> 320). The window is a share of
    /// the STEP, not of the load, so it is the same size for a 30 lb and a 300 lb lift: at 5 lb, 318.5 -> 315 and
    /// 104 -> 100 (exactly one lb short is not "less than").
    static func roundedDown(_ load: Double, increment: Double, unit: LoadUnit = .lb, base: Double = 0) -> Double {
        UnitAwareRounding.round(load, increment: increment, unit: unit, mode: .nearMissDown, base: base)
    }

    /// How close to the next increment, as a share of the increment itself, a computed load must be to take it.
    static let nearMissIncrementFraction = UnitAwareRounding.nearMissFraction

    static let maxCreditedRIR = 4
    /// Sets lighter than this share of the session's heaviest set are warm-ups.
    static let warmupFraction = WorkingSetFilter.warmupFraction

    /// Which rows of an item a seed reads (defined by `WorkingSetFilter`, which analytics shares).
    typealias Role = WorkingSetFilter.Role

    /// Logged working sets: reps and load present, not rest-pause, drop or skipped (`WorkingSetFilter`).
    private static func qualifyingSets(of item: SessionItem, role: Role? = nil) -> [WorkingSetFilter.Row] {
        WorkingSetFilter.qualifyingRows(of: item, role: role)
    }

    /// - Returns: `0` for bodyweight exercises (they never carry a numeric load),
    ///   `nil` when no completed session has a usable logged set for the exercise.
    static func load(
        for exerciseId: String,
        goalReps: Int,
        targetRIR: Int,
        in sessions: [Session],
        loadIncrement: Double,
        unit: LoadUnit = .lb,
        bodyWeight: Double? = nil,
        customExercises: [CustomExercise] = [],
        referenceDate: Date = Date(),
        role: Role = .backOff,
        creditRIR: Bool = false,
        base: Double = 0
    ) -> Double? {
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises) {
            return 0
        }
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)

        var candidates: [(e1rm: Double, date: Date)] = []
        for session in sessions where session.status == .completed && session.countsAsPerformance {
            guard let match = session.items.first(where: {
                ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonicalId
            }) else { continue }
            if match.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == "deload" { continue }

            let sets = qualifyingSets(of: match, role: role)
            guard !sets.isEmpty else { continue }
            var best = 0.0
            for set in WorkingSetFilter.droppingWarmups(sets) {
                let credited = set.reps + (creditRIR ? min(max(set.rir, 0), maxCreditedRIR) : 0)
                best = max(best, E1RMCalculator.e1RM(load: set.load, reps: credited))
            }
            if best > 0 { candidates.append((best, session.date)) }
        }
        guard !candidates.isEmpty else { return nil }

        let e1rm = E1RMCalculator.decayWeightedE1RM(from: candidates, referenceDate: referenceDate)
        let raw = E1RMCalculator.load(for: e1rm, reps: goalReps, targetRIR: targetRIR)
        let seeded = roundedDown(raw, increment: loadIncrement, unit: unit, base: base)
        return seeded > 0 ? seeded : nil
    }

    /// Where a next-meso seed came from (for the preview).
    enum SeedSource: String, Equatable {
        case peak, history, fixed, bodyweight, none

        /// "peak95" for a 0.95 factor, "history", "fixed", "bodyweight", "none".
        func label(factor: Double) -> String {
            self == .peak ? "peak\(Int((factor * 100).rounded()))" : rawValue
        }
    }

    /// Best RIR-credited e1RM of `exerciseId` over `sessions` (the meso being continued), converted to a
    /// load at the prescription and scaled by `factor`, rounded DOWN to the increment.
    ///
    /// Counted: completed sessions only, not on an inserted deload week, not in a maintenance block, and
    /// not a deload-wave item. Sets are the same working sets `load` uses (rest-pause, drop and skipped
    /// sets excluded, sets under half of the session's heaviest set dropped as warm-ups), credited with
    /// their logged RIR (clamped 0...4). Unlike `load`, nothing is averaged: the best set of the best
    /// session wins, so a deload, a maintenance block or an old light session cannot dilute it.
    ///
    /// - Returns: `nil` when no counted set exists. Bodyweight exercises are `0`.
    static func peakLoad(
        for exerciseId: String,
        goalReps: Int,
        targetRIR: Int,
        in sessions: [Session],
        loadIncrement: Double,
        unit: LoadUnit = .lb,
        factor: Double = 0.95,
        customExercises: [CustomExercise] = [],
        role: Role = .backOff,
        creditRIR: Bool = false,
        base: Double = 0
    ) -> Double? {
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises) { return 0 }
        guard let peak = peakE1RM(for: exerciseId, in: sessions, role: role, creditRIR: creditRIR) else { return nil }
        let seeded = roundedDown(E1RMCalculator.load(for: peak, reps: goalReps, targetRIR: targetRIR) * factor,
                                 increment: loadIncrement, unit: unit, base: base)
        return seeded > 0 ? seeded : nil
    }

    /// The best RIR-credited e1RM `peakLoad` converts: completed, not an inserted deload, not maintenance, not a
    /// deload-wave item, working sets only. `nil` when no such set exists.
    ///
    /// `role: nil` (the default) counts EVERY logged row, top sets included: the lifter's peak is a fact
    /// about the lifter, whichever role the set had. `peakLoad` passes the role of the load it seeds.
    static func peakE1RM(for exerciseId: String, in sessions: [Session], role: Role? = nil, creditRIR: Bool = false) -> Double? {
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        var peak = 0.0
        for session in sessions where session.status == .completed && session.countsAsPerformance {
            if session.insertedDeload == true || session.meso?.isMaintenance == true { continue }
            guard let match = session.items.first(where: {
                ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonicalId
            }) else { continue }
            if match.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == "deload" { continue }

            let sets = qualifyingSets(of: match, role: role)
            guard !sets.isEmpty else { continue }
            for set in WorkingSetFilter.droppingWarmups(sets) {
                let credited = set.reps + (creditRIR ? min(max(set.rir, 0), maxCreditedRIR) : 0)
                peak = max(peak, E1RMCalculator.e1RM(load: set.load, reps: credited))
            }
        }
        return peak > 0 ? peak : nil
    }

    /// The starting load for one item of a next meso, and where it came from.
    ///
    /// Order: bodyweight 0; fixed-load (exempt) lifts take the last lifted load; otherwise the peak of
    /// `previousMeso` (x `factor`); otherwise the decay-weighted `load` over all history; otherwise 0.
    static func nextMesoSeed(
        for exerciseId: String,
        goalReps: Int,
        targetRIR: Int,
        previousMeso: [Session],
        allSessions: [Session],
        loadIncrement: Double,
        unit: LoadUnit = .lb,
        bodyWeight: Double? = nil,
        isFixedLoad: Bool,
        factor: Double = 0.95,
        customExercises: [CustomExercise] = [],
        referenceDate: Date = Date(),
        role: Role = .backOff,
        creditRIR: Bool = false,
        base: Double = 0
    ) -> (load: Double, source: SeedSource) {
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customExercises) {
            return (0, .bodyweight)
        }
        if isFixedLoad {
            if let last = SessionItemEditService.lastCompletedLoad(for: exerciseId, in: allSessions) { return (last, .fixed) }
            return (0, .none)
        }
        if let peak = peakLoad(for: exerciseId, goalReps: goalReps, targetRIR: targetRIR, in: previousMeso,
                               loadIncrement: loadIncrement, unit: unit, factor: factor, customExercises: customExercises, role: role, creditRIR: creditRIR, base: base) {
            return (peak, .peak)
        }
        if let h = load(for: exerciseId, goalReps: goalReps, targetRIR: targetRIR, in: allSessions,
                        loadIncrement: loadIncrement, unit: unit, bodyWeight: bodyWeight, customExercises: customExercises,
                        referenceDate: referenceDate, role: role, creditRIR: creditRIR, base: base) {
            return (h, .history)
        }
        return (0, .none)
    }

    /// Context convenience: fetches sessions, custom exercises and the profile's increment/bodyweight.
    static func load(
        for exerciseId: String,
        goalReps: Int,
        targetRIR: Int,
        context: ModelContext
    ) -> Double? {
        let sessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        return load(
            for: exerciseId, goalReps: goalReps, targetRIR: targetRIR, in: sessions,
            loadIncrement: profile?.minLoadIncrement ?? UnitAwareRounding.defaultIncrement(unit: profile?.loadUnit ?? .lb),
            unit: profile?.loadUnit ?? .lb,
            bodyWeight: profile?.bodyWeight,
            customExercises: custom
        )
    }
}

// MARK: - Recap comparison (display only)


/// The recap's "vs last time" section: today's session against the most recent completed session in the same slot and wave
/// (display only: nothing here writes anything or feeds a decision).
///
/// Source: `LastSameLetterPerformance.lastSession`, which shares its slot filter (`isEarlierCompletedSameSlot`) with the
/// "Last A: …" card line, and the sets are read with the card's `workingSets(of:)` and printed with its `body(...)`. So the
/// two can never disagree about which session or which sets "last" means.
struct SessionRecapComparison: Equatable {

    struct Line: Equatable, Identifiable {
        let exerciseId: String
        /// The row the line is about: a lift listed twice has a line for each.
        var itemID: UUID? = nil
        let name: String
        /// Today: "315 × 5·6·5·5", or "skipped (soreness)", or "5·5·5 reps" for a bodyweight lift.
        let today: String
        /// Last time, same shape. Nil when the lift was not in the last session ("new").
        let last: String?
        /// One plain phrase: "10 lb heavier", "1 more set", "2 fewer reps", "same", "new", "skipped (pain)".
        let delta: String
        var id: String { itemID?.uuidString ?? exerciseId }
    }

    /// "vs Legs · Nov 22 (last A week)"; waveless: "vs Legs · Nov 22".
    let header: String
    let todaySets: Int
    let lastSets: Int
    /// Reps on MATCHED sets only: set i today against set i last time, for i up to the smaller count of each lift logged in both
    /// sessions. An extra or a missing set never enters these (it is counted in `extraSets`).
    let matchedTodayReps: Int
    let matchedLastReps: Int
    /// Today's set count minus last time's, over the lifts logged in both sessions (positive = extra sets today).
    let extraSets: Int
    let lines: [Line]
    /// "(excludes: Single Leg Press — skipped)": lifts listed below but left out of the totals (skipped today, or new since last time).
    /// The totals compare only lifts logged in both sessions. Nil when nothing was left out.
    let excludes: String?
    /// Readiness reasons and the session note, when either is present.
    let context: String?

    /// "Matched sets: 71 reps (last 82) — 11 fewer" / "— 4 more" / "— same".
    var matchedLine: String {
        let d = matchedTodayReps - matchedLastReps
        let tail = d == 0 ? "same" : "\(abs(d)) \(d > 0 ? "more" : "fewer")"
        return "Matched sets: \(matchedTodayReps) reps (last \(matchedLastReps)) — \(tail)"
    }

    /// "Extra today: 2 sets" / "1 fewer set" / nil when the set counts are equal.
    var extraLine: String? {
        if extraSets > 0 { return "Extra today: \(extraSets) set\(extraSets == 1 ? "" : "s")" }
        if extraSets < 0 { return "\(-extraSets) fewer set\(extraSets == -1 ? "" : "s")" }
        return nil
    }

    static func make(
        for session: Session,
        allSessions: [Session],
        customExercises: [CustomExercise] = [],
        unit: LoadUnit = .lb,
        calendar: Calendar = .current
    ) -> SessionRecapComparison? {
        guard session.countsAsPerformance else { return nil }   // a reduced session is compared with nothing
        guard session.hasLoggedSet else { return nil }          // nor is one with nothing logged
        guard let (last, wave) = LastSameLetterPerformance.lastSession(for: session, allSessions: allSessions) else { return nil }

        var lines: [Line] = []
        var seen: [String: Int] = [:]      // rows of each lift met so far, in screen order
        let fmt = LoadFormatter(unit: unit)
        // Totals: only lifts logged in BOTH sessions, so a skipped or new lift cannot swing them.
        var todaySets = 0, lastSets = 0, matchedToday = 0, matchedLast = 0, extra = 0
        var left: [String] = []

        for item in session.items.sorted(by: { $0.order < $1.order }) {
            let canonical = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
            let position = seen[canonical, default: 0]
            seen[canonical] = position + 1
            let isBW = ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)
            let name = item.exerciseNameSnapshot ?? ExerciseCatalog.displayName(for: item.exerciseId)
            let today = LastSameLetterPerformance.workingSets(of: item, isBodyweight: isBW)

            // Last time's item: the same lift, on the wave the card line uses (its OWN wave), with logged sets.
            var lastSetsForLift: [LastLetterPerformance.SetEntry]?
            let lastRows = last.rows(of: canonical).filter {
                wave == nil || $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == wave
            }
            // Listed once today: last time's first row with a logged set. Listed more than once: the row at the same position.
            let candidates = session.rows(of: canonical).count > 1 ? Array(lastRows.dropFirst(position).prefix(1)) : lastRows
            for c in candidates {
                let s = LastSameLetterPerformance.workingSets(of: c, isBodyweight: isBW)
                if !s.isEmpty { lastSetsForLift = s; break }
            }

            if today.isEmpty {
                // Never logged: not part of the recap. Skipped: shown with its reason.
                guard let reason = skipReason(of: item) else { continue }
                let text = "skipped (\(reason))"
                lines.append(Line(exerciseId: item.exerciseId, itemID: item.id, name: name, today: text,
                                  last: lastSetsForLift.map { setsText(of: $0, isBW: isBW, unit: unit) }, delta: text))
                left.append("\(name) — skipped")
                continue
            }

            let todayText = setsText(of: today, isBW: isBW, unit: unit)

            guard let lastForLift = lastSetsForLift else {
                lines.append(Line(exerciseId: item.exerciseId, itemID: item.id, name: name, today: todayText, last: nil, delta: "new"))
                left.append("\(name) — new")
                continue
            }
            todaySets += today.count; lastSets += lastForLift.count
            let matched = min(today.count, lastForLift.count)
            let matchedTodayLift = today.prefix(matched).reduce(0) { $0 + $1.reps }
            let matchedLastLift = lastForLift.prefix(matched).reduce(0) { $0 + $1.reps }
            matchedToday += matchedTodayLift; matchedLast += matchedLastLift
            extra += today.count - lastForLift.count

            // Up to two deltas, in this order: load change, reps on matched sets (always: "same reps" when equal), set count.
            // Bodyweight: reps only.
            var deltas: [String] = []
            let loadDiff = (today.map(\.load).max() ?? 0) - (lastForLift.map(\.load).max() ?? 0)
            if !isBW, abs(loadDiff) > 0.0001 {
                deltas.append("\(fmt.number(abs(loadDiff))) \(unit.label) \(loadDiff > 0 ? "heavier" : "lighter")")
            }
            let repDiff = matchedTodayLift - matchedLastLift
            deltas.append(repDiff == 0 ? "same reps" : "\(abs(repDiff)) \(repDiff > 0 ? "more" : "fewer") rep\(abs(repDiff) == 1 ? "" : "s") on matched sets")
            let setDiff = today.count - lastForLift.count
            if !isBW, setDiff != 0 { deltas.append("\(abs(setDiff)) \(setDiff > 0 ? "more" : "fewer") set\(abs(setDiff) == 1 ? "" : "s")") }
            let delta = deltas.prefix(2).joined(separator: " · ")
            lines.append(Line(exerciseId: item.exerciseId, itemID: item.id, name: name, today: todayText,
                              last: setsText(of: lastForLift, isBW: isBW, unit: unit), delta: delta))
        }

        let day = (session.dayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let df = DateFormatter()
        df.calendar = calendar; df.timeZone = calendar.timeZone
        df.setLocalizedDateFormatFromTemplate("MMMd")
        var header = "vs \(day) · \(df.string(from: last.date))"
        if let wave { header += " (last \(wave.uppercased()) week)" }

        return SessionRecapComparison(
            header: header, todaySets: todaySets, lastSets: lastSets, matchedTodayReps: matchedToday, matchedLastReps: matchedLast, extraSets: extra,
            lines: lines, excludes: left.isEmpty ? nil : "(excludes: \(left.joined(separator: "; ")))", context: contextLine(for: session)
        )
    }

    // MARK: - Pieces

    /// "315 × 5·6·5·5" (a load change starts a new group); bodyweight "5·5·5 reps".
    private static func setsText(of sets: [LastLetterPerformance.SetEntry], isBW: Bool, unit: LoadUnit) -> String {
        LastLetterPerformance.body(sets: sets, isBodyweight: isBW, unit: unit, repSeparator: "·", loadSeparator: " × ")
    }

    /// The reason of the first skipped row ("pain", "soreness", …), "skipped" text when the row has none; nil when no row was skipped.
    private static func skipReason(of item: SessionItem) -> String? {
        guard let i = item.restPausePatternsBySet.firstIndex(of: SessionEditSafety.skipMarker) else { return nil }
        let raw = item.setFeedbackBySet.indices.contains(i) ? item.setFeedbackBySet[i] : ""
        return raw.isEmpty ? "no reason given" : raw
    }

    private static func contextLine(for session: Session) -> String? {
        var parts: [String] = session.readinessReasons.map(\.label)
        if session.shortOnTime == true { parts.append("Short on time") }
        var out = parts.isEmpty ? "" : parts.joined(separator: ", ")
        // The lifter's own per-exercise notes (`SessionItem.sessionNote`). `Session.sessionNotes` is app-written ("Legs A · A wave"):
        // provenance, never shown as the lifter's note.
        for item in session.items.sorted(by: { $0.order < $1.order }) {
            let note = (item.sessionNote ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty else { continue }
            let name = item.exerciseNameSnapshot ?? ExerciseCatalog.displayName(for: item.exerciseId)
            out += (out.isEmpty ? "" : " · ") + "\(name): \(note)"
        }
        return out.isEmpty ? nil : out
    }
}


// MARK: - Bodyweight coach line (display only)

/// A bodyweight lift has no load to progress, so the load coach says nothing for it (`CoachingEngine.recommend` returns nil at a
/// suggested load of 0). Its line is about reps: "30 reps, up from 24." It compares only like with like, from the card's "Last"
/// lookup: its own week letter on this program day, in this block or else an earlier one (with no letter, this program day of this
/// block). Never another letter or another program day. When the two were counted over different numbers of sets it says both:
/// "32 reps in 4 sets, up from 22 in 3." Shown once every planned set is logged. Changes no load and no plan.
enum BodyweightCoachLine {
    static func message(for item: SessionItem, in session: Session, allSessions: [Session], customExercises: [CustomExercise] = []) -> String? {
        guard ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises) else { return nil }
        let today = LastSameLetterPerformance.workingSets(of: item, isBodyweight: true)
        guard !today.isEmpty, today.count >= max(1, item.targetSets) else { return nil }
        let total = today.reduce(0) { $0 + $1.reps }
        /// The last session can list the lift more than once: every entry of it counts.
        func counted(_ entries: [SessionItem]) -> [LastLetterPerformance.SetEntry] {
            entries.flatMap { LastSameLetterPerformance.workingSets(of: $0, isBodyweight: true) }
        }
        let previous: [SessionItem]
        switch LastSameLetterPerformance.last(for: item, in: session, allSessions: allSessions, customExercises: customExercises,
                                              likeForLike: true) {
        case .thisDay(_, let entries), .earlierBlock(_, _, let entries): previous = entries
        default: return "\(total) reps."
        }
        let earlier = counted(previous)
        let before = earlier.reduce(0) { $0 + $1.reps }
        let differ = earlier.count != today.count
        let now = differ ? "\(total) reps in \(today.count) \(today.count == 1 ? "set" : "sets")" : "\(total) reps"
        let then = differ ? " in \(earlier.count)" : ""
        if total > before { return "\(now), up from \(before)\(then)." }
        if total < before { return "\(now), down from \(before)\(then)." }
        return "\(now), the same as last time\(then)."
    }
}
