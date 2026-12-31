import Foundation
import SwiftData

/// What the app sized an item's opening load to, and what from. Written only where a sizing rule writes that load (new block, Start next
/// meso, the prepared wave block, swap, Replace), so a hand edit or a coach write leaves it as it is. Nothing reads it to decide a load.
nonisolated struct SizedRecord: Codable, Equatable {
    struct Row: Codable, Equatable {
        /// The load as sized (stored lb).
        var load: Double
        /// Which rule: "peak", "history", "fixed", "lastLogged", "maintenance", "anchor", "deload-…".
        var rule: String
        /// The performed set it was sized from, where the rule has one. A "history" or "anchor" load blends several sessions: the newest.
        var sourceDate: Date? = nil
        var sourceLoad: Double? = nil
        var sourceReps: Int? = nil
        /// The RIR the source set was read at.
        var sourceRIR: Int? = nil
        var verdictFactor: Double? = nil
        var timeFactor: Double? = nil
    }

    /// The lift sized. A record whose lift is not the item's lift is left over from before the item was changed.
    var exerciseId: String
    var backOff: Row? = nil
    var top: Row? = nil
    var build: String

    init?(exerciseId: String, backOff: Row?, top: Row? = nil, build: String = SizedRecord.currentBuild) {
        guard backOff != nil || top != nil else { return nil }
        self.exerciseId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        self.backOff = backOff
        self.top = top
        self.build = build
    }

    static var currentBuild: String { "\(BuildInfo.version) (\(BuildInfo.build)) \(BuildInfo.commit)" }
}

extension OpeningLoad.Sizing {
    /// This sizing as the record of a written `load`; nil when no load was written.
    func record(writing load: Double) -> SizedRecord.Row? {
        guard load > 0 else { return nil }
        let set = sets.max { $0.date < $1.date }
        let cut = source == .peak || source == .history
        return SizedRecord.Row(load: load, rule: source.rawValue, sourceDate: set?.date, sourceLoad: set?.load, sourceReps: set?.reps,
                               sourceRIR: set?.rir, verdictFactor: cut ? verdictFactor : nil, timeFactor: cut ? timeFactor : nil)
    }
}

/// The one opening-load rule: the load a lift starts a new block at, from what the lifter performed.
///
/// Used, through `OpeningLoads`, by "Start next meso" (main sets and top set) and by the prepared wave block (schedule, start today,
/// activation). The other paths that write an opening load still use the anchors in `ProgramGenerator` / `MaintenanceProgramSeeder`.
///
/// 1. Source: a performed set's e1RM = load x (1 + reps/30) / (1 - 0.025 x RIR), with the RIR `rirUsed` decides.
/// 2. The best set of the previous block, x the share its verdict sets. With none there, the decay-weighted best sets of all history
///    (no verdict share: a verdict describes the previous block).
/// 3. x the share the time since the lift was last trained sets (`timeFactor`). Both cuts apply.
/// 4. Target: the existing inverse, `E1RMCalculator.load(for:reps:targetRIR:)` (2.5% per target RIR).
/// 5. `loadable`: base weight, the lifter's step, down with near-miss up, max-load cap.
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
        case .progressing?, .plateaued?: return 0.95
        case .declining?: return 0.85
        case .insufficient?, nil: return 1.0
        }
    }

    // MARK: - Time since the lift was last trained

    /// The share for the days from the lift's last working set to the block start: 0-14 days 1.0, 15-28 days 0.95, longer 0.90.
    /// nil (no working set on record) is 1.0: there is nothing to size from either.
    static func timeFactor(daysSinceLastSet days: Int?) -> Double {
        guard let days, days > 14 else { return 1.0 }
        return days <= 28 ? 0.95 : 0.90
    }

    /// Whole days from the lift's last working set to `blockStart`. Every completed session counts, deload, maintenance and reduced ones
    /// included (it is about when the lift was last done, not what it is sized from).
    static func daysSinceLastSet(of exerciseId: String, in history: [Session], blockStart: Date, calendar: Calendar = .current) -> Int? {
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let last = history.filter { session in
            session.status == .completed && session.items.contains {
                ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonical && !WorkingSetFilter.workingRows(of: $0).isEmpty
            }
        }.map(\.date).max()
        return last.flatMap { calendar.dateComponents([.day], from: calendar.startOfDay(for: $0), to: calendar.startOfDay(for: blockStart)).day }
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
        /// The whole share applied: the verdict's x the time's.
        var factor: Double = 1
        /// The verdict's share (1 unless the source is the previous block's peak).
        var verdictFactor: Double = 1
        var timeFactor: Double = 1
        /// Days from the lift's last working set to the block start.
        var daysSinceLastSet: Int? = nil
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

    /// The opening load of `exerciseId` at `goalReps` and `targetRIR` for a block starting on `blockStart`. `role` picks the rows it is sized from (back-offs, or top sets).
    static func size(for exerciseId: String, goalReps: Int, targetRIR: Int, role: WorkingSetFilter.Role = .backOff,
                     verdict: ExerciseVerdict?, previousBlock: [Session], history: [Session], blockStart: Date, settings: Settings) -> Sizing {
        let profile = settings.profile, custom = settings.customExercises
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: custom) { return Sizing(load: 0, source: .bodyweight) }
        if UserProfile.isProgressionExempt(exerciseId: exerciseId, profile: profile) {
            let last = SessionItemEditService.lastCompletedLoad(for: exerciseId, in: history)
            return Sizing(load: last ?? 0, source: last == nil ? .none : .fixed)
        }
        let days = daysSinceLastSet(of: exerciseId, in: history, blockStart: blockStart), time = timeFactor(daysSinceLastSet: days)
        func opening(_ e1RM: Double, verdictShare: Double, source: HistorySeedLoad.SeedSource, sets: [SourceSet]) -> Sizing {
            let share = verdictShare * time
            let load = loadable(E1RMCalculator.load(for: e1RM, reps: goalReps, targetRIR: targetRIR) * share,
                                step: UserProfile.loadStep(for: exerciseId, profile: profile, unit: settings.unit), unit: settings.unit,
                                base: UserProfile.loadBase(for: exerciseId, profile: profile),
                                cap: UserProfile.effectiveMaxLoad(for: exerciseId, profile: profile, customExercises: custom))
            return Sizing(load: load, source: source, factor: share, verdictFactor: verdictShare, timeFactor: time, daysSinceLastSet: days, sets: sets)
        }
        if let best = bestSets(of: exerciseId, in: previousBlock, role: role, settings: settings).max(by: { $0.e1RM < $1.e1RM }) {
            return opening(best.e1RM, verdictShare: factor(for: verdict), source: .peak, sets: [best])
        }
        let sets = bestSets(of: exerciseId, in: history, role: role, settings: settings)
        guard !sets.isEmpty else { return Sizing(load: 0, source: .none) }
        let e1RM = E1RMCalculator.decayWeightedE1RM(from: sets.map { ($0.e1RM, $0.date) }, referenceDate: settings.referenceDate)
        return opening(e1RM, verdictShare: 1, source: .history, sets: sets)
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

/// The opening loads of one new block. What the rule reads (verdicts, effort setting, the lifter's settings) is resolved once, here, so
/// every path that previews or writes the loads of a block gets the same ones from the same data. Nothing depends on the clock: the
/// age of a set is counted to the block's start day.
final class OpeningLoads {
    private let previousBlock: [Session]
    private let history: [Session]
    private let blockStart: Date
    private let settings: OpeningLoad.Settings
    private let verdicts: [String: ExercisePerformanceSummary]
    private var cache: [String: OpeningLoad.Sizing] = [:]

    /// - Parameter history: every session outside the new block, the previous block's included.
    init(previous: MesoBlock?, history: [Session], startDate: Date, profile: UserProfile?, customExercises: [CustomExercise], calendar: Calendar = .current) {
        previousBlock = previous?.sessions ?? []
        self.history = history
        blockStart = calendar.startOfDay(for: startDate)
        let lastDone = history.filter { $0.status == .completed && $0.countsAsPerformance }.max { $0.date < $1.date }
        settings = OpeningLoad.Settings(
            profile: profile, customExercises: customExercises, effortOff: EffortTracking.mode == .off,
            ratingsAllZero: CoachingEngine.lifterRatingsUninformative(asOf: lastDone, allSessions: history, policy: .shipped),
            referenceDate: blockStart)
        let summaries = previous.flatMap { p in
            MesoPerformanceAnalyzer.analyze(meso: p, allPriorSessions: history.filter { $0.meso?.persistentModelID != p.persistentModelID }, bodyWeight: profile?.bodyWeight)
        }?.exerciseSummaries ?? []
        verdicts = Dictionary(summaries.map { ($0.exerciseId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func size(for exerciseId: String, goalReps: Int, targetRIR: Int, role: WorkingSetFilter.Role = .backOff) -> OpeningLoad.Sizing {
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let key = "\(canonical)|\(goalReps)|\(targetRIR)|\(role)"
        if let hit = cache[key] { return hit }
        let sizing = OpeningLoad.size(for: exerciseId, goalReps: goalReps, targetRIR: targetRIR, role: role, verdict: verdicts[canonical]?.verdict,
                                      previousBlock: previousBlock, history: history, blockStart: blockStart, settings: settings)
        cache[key] = sizing
        return sizing
    }

    /// Why a load opens where it does, for the preview: the verdict, the layoff and the share of the best both leave. nil when nothing was cut.
    func reason(for exerciseId: String, _ sizing: OpeningLoad.Sizing) -> String? {
        guard sizing.source == .peak || sizing.source == .history, sizing.factor < 1 else { return nil }
        let summary = verdicts[ExerciseCatalog.canonicalExerciseId(for: exerciseId)]
        var why: [String] = []
        if sizing.verdictFactor < 1 {
            switch summary?.verdict {
            case .progressing?: why.append("Progressing")
            case .plateaued?: why.append((summary?.flatForLast ?? 0) >= 2 ? "Holding for \(summary?.flatForLast ?? 0) sessions" : "Holding")
            case .declining?: why.append("Declining")
            case .insufficient?, nil: break
            }
        }
        if sizing.timeFactor < 1, let days = sizing.daysSinceLastSet { why.append("\(days) days since you trained it") }
        let share = Int((sizing.factor * 100).rounded())
        return "\(why.joined(separator: ", ")): starting at \(share)% of your \(sizing.source == .peak ? "best" : "recent level")."
    }
}
