import Foundation

/// The one opening-load rule: the load a lift starts a new block at, from what the lifter performed.
///
/// NOTHING CALLS THIS YET. Each path that writes an opening load moves onto it in its own commit; until then they use
/// `HistorySeedLoad.nextMesoSeed` and the anchors in `ProgramGenerator` / `MaintenanceProgramSeeder`.
///
/// 1. Source: a performed set's e1RM = load x (1 + reps/30) / (1 - 0.025 x RIR), with the RIR `rirUsed` decides.
/// 2. The best set of the previous block, x the share its verdict sets. With none there, the decay-weighted best sets of all history
///    (no share: a verdict describes the previous block).
/// 3. Target: the existing inverse, `E1RMCalculator.load(for:reps:targetRIR:)` (2.5% per target RIR).
/// 4. `loadable`: base weight, the lifter's step, down with near-miss up, max-load cap.
///
/// A bodyweight lift is 0; a fixed-load lift keeps the load it was last lifted at. A deload week is not sized here (`DeloadRule`).
enum OpeningLoad {

    // MARK: - RIR of a source set

    /// Why a source set was read at the RIR it was.
    enum RIRReason: String, Equatable {
        case logged
        /// Logged above the session's target + 1: read as target + 1.
        case capped
        // The session's target RIR is used instead of a logged one:
        case notLogged, allZeroRatings, effortOff, isolation
    }

    /// The RIR a source set is read at: the logged one, at most the session's target + 1; the session's target when none was logged,
    /// when the lifter's ratings say nothing (all zero), when effort tracking is off, or on an isolation lift.
    static func rirUsed(logged: Int?, target: Int, isCompound: Bool, effortOff: Bool, ratingsAllZero: Bool) -> (rir: Int, reason: RIRReason) {
        let target = max(0, target)
        if effortOff { return (target, .effortOff) }
        if !isCompound { return (target, .isolation) }
        guard let logged else { return (target, .notLogged) }
        if ratingsAllZero { return (target, .allZeroRatings) }
        return logged > target + 1 ? (target + 1, .capped) : (logged, .logged)
    }

    // MARK: - Verdict share

    /// The share of its previous-block best a lift opens at. No verdict reads as insufficient: nothing says it should open lower.
    static func factor(for verdict: ExerciseVerdict?) -> Double {
        switch verdict {
        case .progressing?: return 0.95
        case .plateaued?: return 0.90
        case .declining?: return 0.85
        case .insufficient?, nil: return 1.0
        }
    }

    // MARK: - Loadable weight

    /// `raw` as a weight that can be loaded: base plus whole steps, rounded down (a near miss goes up), never above `cap` rounded down
    /// to a loadable weight. Under the base (the empty bar) it is the base. 0 when nothing loadable is within the cap.
    /// Loads and `cap` are stored lb; `step` and `base` are in `unit`.
    static func loadable(_ raw: Double, step: Double, unit: LoadUnit, base: Double, cap: Double?) -> Double {
        guard raw > 0 else { return 0 }
        let bar = unit.toStoredLb(max(0, base))
        let load = max(bar, HistorySeedLoad.roundedDown(raw, increment: step, unit: unit, base: base))
        guard let cap else { return load }
        guard cap >= bar else { return 0 }
        return min(load, UnitAwareRounding.round(cap, increment: step, unit: unit, mode: .down, base: base))
    }

    // MARK: - Sizing

    /// A performed working set a load was sized from.
    struct SourceSet: Equatable {
        let date: Date
        let load: Double
        let reps: Int
        let loggedRIR: Int?
        /// The target RIR of the session the set was done in.
        let targetRIR: Int
        let rir: Int
        let reason: RIRReason
        var e1RM: Double { E1RMCalculator.e1RM(load: load, reps: reps, rir: rir) }
    }

    struct Sizing: Equatable {
        let load: Double
        let source: HistorySeedLoad.SeedSource
        /// The verdict share applied (1 unless the source is the previous block's peak).
        var factor: Double = 1
        /// The set(s) behind the load: the best set of the previous block, or the best set of each session of the decay-weighted history.
        var sets: [SourceSet] = []
    }

    /// What the rule reads besides the sessions: the lifter's settings, resolved by the caller.
    struct Settings {
        var profile: UserProfile?
        var customExercises: [CustomExercise] = []
        var effortOff = false
        /// `CoachingEngine.lifterRatingsUninformative`: every recent compound rating is 0.
        var ratingsAllZero = false
        var referenceDate = Date()
        var unit: LoadUnit { profile?.loadUnit ?? .lb }
    }

    /// The opening load of `exerciseId` at `goalReps` and `targetRIR`. `role` picks the rows it is sized from (back-offs, or top sets).
    static func size(for exerciseId: String, goalReps: Int, targetRIR: Int, role: WorkingSetFilter.Role = .backOff,
                     verdict: ExerciseVerdict?, previousBlock: [Session], history: [Session], settings: Settings) -> Sizing {
        let profile = settings.profile, custom = settings.customExercises
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: custom) { return Sizing(load: 0, source: .bodyweight) }
        if UserProfile.isProgressionExempt(exerciseId: exerciseId, profile: profile) {
            let last = SessionItemEditService.lastCompletedLoad(for: exerciseId, in: history)
            return Sizing(load: last ?? 0, source: last == nil ? .none : .fixed)
        }
        func opening(_ e1RM: Double, share: Double) -> Double {
            loadable(E1RMCalculator.load(for: e1RM, reps: goalReps, targetRIR: targetRIR) * share,
                     step: UserProfile.loadStep(for: exerciseId, profile: profile, unit: settings.unit), unit: settings.unit,
                     base: UserProfile.loadBase(for: exerciseId, profile: profile),
                     cap: UserProfile.effectiveMaxLoad(for: exerciseId, profile: profile, customExercises: custom))
        }
        if let best = bestSets(of: exerciseId, in: previousBlock, role: role, settings: settings).max(by: { $0.e1RM < $1.e1RM }) {
            let share = factor(for: verdict)
            return Sizing(load: opening(best.e1RM, share: share), source: .peak, factor: share, sets: [best])
        }
        let sets = bestSets(of: exerciseId, in: history, role: role, settings: settings)
        guard !sets.isEmpty else { return Sizing(load: 0, source: .none) }
        let e1RM = E1RMCalculator.decayWeightedE1RM(from: sets.map { ($0.e1RM, $0.date) }, referenceDate: settings.referenceDate)
        return Sizing(load: opening(e1RM, share: 1), source: .history, sets: sets)
    }

    /// Every working set of `exerciseId` in one session that counts (see `bestSets`), read at the RIR `rirUsed` decides.
    static func sourceSets(of exerciseId: String, in session: Session, role: WorkingSetFilter.Role?, settings: Settings) -> [SourceSet] {
        guard session.status == .completed, session.countsAsPerformance, session.insertedDeload != true, session.meso?.isMaintenance != true else { return [] }
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        guard let item = session.items.first(where: { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonical }),
              item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() != "deload" else { return [] }
        let isCompound = settings.customExercises.first { $0.id == canonical }?.resolvedIsCompound ?? RIREntry.isCompound(canonical)
        return WorkingSetFilter.workingRows(of: item, role: role).map { row in
            let target = row.isTop ? (item.topRIR ?? item.targetRIR) : item.targetRIR
            let used = rirUsed(logged: row.loggedRIR, target: target, isCompound: isCompound,
                               effortOff: settings.effortOff, ratingsAllZero: settings.ratingsAllZero)
            return SourceSet(date: session.date, load: row.load, reps: row.reps, loggedRIR: row.loggedRIR, targetRIR: target,
                             rir: used.rir, reason: used.reason)
        }
    }

    /// The best set of each session that counts: completed, not reduced, not an inserted deload, not maintenance, not a deload-wave item;
    /// warm-ups, rest-pause, drop and skipped sets are left out (the sessions and sets `HistorySeedLoad.peakE1RM` counts).
    private static func bestSets(of exerciseId: String, in sessions: [Session], role: WorkingSetFilter.Role, settings: Settings) -> [SourceSet] {
        sessions.compactMap { sourceSets(of: exerciseId, in: $0, role: role, settings: settings).max { $0.e1RM < $1.e1RM } }
    }
}
