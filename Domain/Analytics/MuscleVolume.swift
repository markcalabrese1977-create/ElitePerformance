// Domain/Analytics/MuscleVolume.swift
import Foundation

/// A weekly target band for one muscle, in weighted hard sets per week.
struct MuscleSetRange: Equatable {
    var min: Double
    var max: Double

    /// "10–20", as shown beside a muscle's sets.
    var text: String { "\(Int(min))–\(Int(max))" }
}

/// Default weekly set ranges per fine muscle and how they are stored.
///
/// The defaults follow commonly cited hypertrophy guidance (roughly: a minimum effective volume of ~6-10 hard sets per
/// muscle per week, productive growth up to ~16-20, more than that rarely worth the recovery cost; small or heavily
/// indirectly-trained muscles - front delts, forearms, adductors, lower back - need little or no direct work). They are a
/// STARTING POINT, not a prescription: every number is adjustable per lifter and is stored on `UserProfile`
/// (`muscleSetRangesStored`, keys "<muscle>.min" / "<muscle>.max"; only overrides are stored, so a changed default
/// reaches lifters who never edited a range). Ranges apply to WEIGHTED sets (primary 1.0 + synergists 0.25-0.5).
enum MuscleVolumeRanges {

    static let defaults: [FineMuscle: MuscleSetRange] = [
        .chest: .init(min: 10, max: 20),
        .lats: .init(min: 10, max: 20),
        .upperBack: .init(min: 8, max: 20),
        .frontDelts: .init(min: 0, max: 10),
        .sideDelts: .init(min: 8, max: 22),
        .rearDelts: .init(min: 6, max: 20),
        .biceps: .init(min: 8, max: 20),
        .triceps: .init(min: 6, max: 18),
        .quads: .init(min: 8, max: 18),
        .hamstrings: .init(min: 6, max: 16),
        .glutes: .init(min: 4, max: 16),
        .calves: .init(min: 8, max: 18),
        .abs: .init(min: 4, max: 16),
        .forearms: .init(min: 0, max: 10),
        .adductors: .init(min: 0, max: 10),
        .lowerBack: .init(min: 0, max: 8),
    ]

    /// Defaults with the lifter's overrides applied. A malformed or inverted override (max < min) is ignored.
    static func resolved(stored: [String: Double]?) -> [FineMuscle: MuscleSetRange] {
        var out = defaults
        for m in FineMuscle.allCases {
            guard var r = out[m] else { continue }
            if let v = stored?["\(m.rawValue).min"], v >= 0 { r.min = v }
            if let v = stored?["\(m.rawValue).max"], v >= 0 { r.max = v }
            if r.max >= r.min { out[m] = r }
        }
        return out
    }

    /// The overrides to store for `ranges`: only the numbers that differ from the defaults; nil when there are none.
    static func overrides(for ranges: [FineMuscle: MuscleSetRange]) -> [String: Double]? {
        var out: [String: Double] = [:]
        for m in FineMuscle.allCases {
            guard let r = ranges[m], let d = defaults[m] else { continue }
            if r.min != d.min { out["\(m.rawValue).min"] = r.min }
            if r.max != d.max { out["\(m.rawValue).max"] = r.max }
        }
        return out.isEmpty ? nil : out
    }
}

extension UserProfile {
    /// The lifter's weekly set ranges (defaults + overrides). Setting stores only the differences from the defaults.
    var muscleSetRanges: [FineMuscle: MuscleSetRange] {
        get { MuscleVolumeRanges.resolved(stored: muscleSetRangesStored) }
        set { muscleSetRangesStored = MuscleVolumeRanges.overrides(for: newValue) }
    }
}

/// Hard sets per week per fine muscle.
struct MuscleWeek: Equatable {
    /// A calendar week: Monday (ISO week) 00:00. A meso week: the first day of its sessions.
    let weekStart: Date
    /// Weighted hard sets: each hard set credits every muscle with its share (primary 1.0, synergists 0.25-0.5).
    var sets: [FineMuscle: Double]
    /// Hard sets of exercises whose primary (share 1.0) is that muscle.
    var directSets: [FineMuscle: Double]
    /// Hard sets of exercises with no mapping (a custom exercise the lifter has not mapped): in no muscle's total.
    var unmappedSets: Double = 0
    var unmappedByExercise: [String: Double] = [:]
    /// Regular completed sessions in the week that logged hard sets.
    var sessions: Int
    /// Sessions the block scheduled in the week (by planned date, else date), and how many of them were completed.
    var plannedSessions: Int = 0
    /// The week's sessions are a Flexible block's: no number was planned for it.
    var isFlexible: Bool = false
    var completedSessions: Int = 0
    /// Any session of the week was a deload (its sets are not hard sets of regular training).
    var hasDeload = false
    /// A calendar week: fully elapsed at the `asOf` of the computation. A meso week: nothing left to do in it (`TrainingWeek`).
    var isComplete: Bool
    /// The block's week number; nil for a calendar week.
    var mesoWeek: Int? = nil

    /// completed / planned (1 when nothing was planned).
    var adherence: Double { plannedSessions == 0 ? 1 : Double(completedSessions) / Double(plannedSessions) }
    /// A week with fewer than `MuscleVolume.minAdherence` of its planned sessions done: its volume understates the plan.
    var isIncomplete: Bool { adherence < MuscleVolume.minAdherence }
    /// Counts towards an average: complete, at least 70% of its planned sessions done, and no deload.
    var counts: Bool { isComplete && !isIncomplete && !hasDeload }

    /// The week's cell on Analytics.
    var sessionsText: String { (isFlexible ? "\(completedSessions)" : "\(completedSessions)/\(plannedSessions)") + (hasDeload ? " D" : "") }
}

extension MuscleWeek {
    /// THE per-set -> per-muscle step, shared by actual volume (`MuscleVolume.weekly`, one hard set at a time) and planned
    /// volume (`PlannedVolume`, a slot's planned sets at once). Credits `sets` hard sets of `exerciseId` to every muscle it
    /// trains by its share (primary 1.0, synergists 0.25-0.5; a built-in uses its table row, a custom exercise the lifter's
    /// mapping). An exercise with neither is counted as unmapped and credited to no muscle.
    mutating func credit(exerciseId: String, sets count: Double, customShares: [String: [FineMuscle: Double]] = [:]) {
        guard count > 0 else { return }
        if let shares = ExerciseMuscleShares.shares(for: exerciseId) ?? customShares[exerciseId], !shares.isEmpty {
            for (m, share) in shares {
                sets[m, default: 0] += share * count
                if share >= 1 { directSets[m, default: 0] += count }
            }
        } else {
            unmappedSets += count
            unmappedByExercise[exerciseId, default: 0] += count
        }
    }
}

enum MuscleVolume {
    enum Status: String { case below, within, above }

    /// A week with less than this fraction of its planned sessions completed is reported separately.
    static let minAdherence = 0.70

    /// The block the lifter is in: the meso of the latest completed regular (non-maintenance) session.
    static func currentMesoKey(in snapshot: AnalyticsSnapshot) -> String? {
        snapshot.sessions.filter { $0.isPerformed && !$0.isMaintenance }
            .max { $0.date < $1.date }?.mesoKey
    }

    /// The lifter's saved mappings of custom exercises (id -> shares). Customs without one are absent.
    static func customShares(from customs: [CustomExercise]) -> [String: [FineMuscle: Double]] {
        var out: [String: [FineMuscle: Double]] = [:]
        for c in customs { if let s = c.fineShares { out[c.id] = s } }
        return out
    }

    /// Suggested mappings (closest built-in by name) for customs the lifter has not mapped. For REPORTS that mark them as
    /// suggestions; the totals of the app never use them.
    static func suggestedShares(for customs: [CustomExercise]) -> [String: [FineMuscle: Double]] {
        var out: [String: [FineMuscle: Double]] = [:]
        for c in customs where c.fineShares == nil {
            if let s = MuscleSuggester.suggest(name: c.name, coarse: MuscleGroup(rawValue: c.primaryMuscleRaw) ?? .chest) { out[c.id] = s.shares }
        }
        return out
    }

    /// Hard sets per fine muscle per week (`TrainingWeek`: meso weeks of the block, calendar weeks outside one), oldest first. A hard set is the P1 definition
    /// (`SetRecord.countsAsHardSet`: regular completed training, warm-ups, skips and rest-pause/drop add-ons out, the
    /// base set of a rest-pause/drop series in once). `mesoKey` restricts to one block (nil: all training).
    /// A built-in uses its table row, a custom exercise `customShares`; anything else is counted as unmapped and credited to
    /// no muscle.
    static func weekly(in snapshot: AnalyticsSnapshot, mesoKey: String? = nil, asOf: Date,
                       customShares: [String: [FineMuscle: Double]] = [:]) -> [MuscleWeek] {
        if let mesoKey, mesoKey != "none" { return mesoWeeks(in: snapshot, mesoKey: mesoKey, asOf: asOf, customShares: customShares) }
        var byWeek: [Date: MuscleWeek] = [:]
        var sessionKeys: [Date: Set<String>] = [:]
        func week(_ ws: Date) -> MuscleWeek {
            byWeek[ws] ?? MuscleWeek(weekStart: ws, sets: [:], directSets: [:], sessions: 0, isComplete: ws.addingTimeInterval(7 * 86_400) <= asOf)
        }
        for s in snapshot.sets where s.countsAsHardSet && s.sessionDate <= asOf {
            if let mesoKey, s.mesoKey != mesoKey { continue }
            let ws = FatigueMonitor.weekStart(s.sessionDate)
            var w = week(ws)
            w.credit(exerciseId: s.exerciseId, sets: 1, customShares: customShares)
            byWeek[ws] = w
            sessionKeys[ws, default: []].insert(s.sessionKey)
        }
        // Schedule adherence per week, from the block's session records.
        for r in snapshot.sessions where r.date <= asOf || (r.plannedDate ?? r.date) <= asOf {
            if let mesoKey, r.mesoKey != mesoKey { continue }
            if r.isMaintenance || (r.isInsertedDeload && !r.isPerformed) { continue }
            // A Flexible block has no sessions due in a week: one counts in the week it was done, or as planned in the week it was skipped.
            if r.isFlexibleBlock && !r.isPerformed && !r.isSkipped { continue }
            let ws = FatigueMonitor.weekStart(r.isFlexibleBlock && r.isPerformed ? r.date : r.plannedDate ?? r.date)
            guard byWeek[ws] != nil else { continue }
            var w = byWeek[ws]!
            w.plannedSessions += 1
            if r.isPerformed { w.completedSessions += 1 }
            if r.isDeloadWeek || r.isInsertedDeload { w.hasDeload = true }
            if r.isFlexibleBlock { w.isFlexible = true }
            byWeek[ws] = w
        }
        return byWeek.keys.sorted().map { ws in
            var w = byWeek[ws]!
            w.sessions = sessionKeys[ws]?.count ?? 0
            return w
        }
    }

    /// The meso weeks of one block: every week up to the last one trained or skipped, and the week in progress.
    private static func mesoWeeks(in snapshot: AnalyticsSnapshot, mesoKey: String, asOf: Date,
                                  customShares: [String: [FineMuscle: Double]]) -> [MuscleWeek] {
        let records = snapshot.sessions.filter {
            $0.mesoKey == mesoKey && !$0.isMaintenance && !($0.isInsertedDeload && !$0.isPerformed)
        }
        let flexible = records.contains(where: \.isFlexibleBlock)
        let finished = records.contains(where: \.isBlockFinished)
        func happened(_ r: SessionRecord) -> Bool { r.isPerformed && r.date <= asOf }
        let slots = records.map {
            TrainingWeek.Slot(week: $0.weekIndex, date: $0.plannedDate ?? $0.date,
                              isResolved: ($0.status == .completed && $0.date <= asOf) || $0.isSkipped,
                              isPerformed: happened($0), isAdded: $0.isAddedByLifter)
        }
        let complete = TrainingWeek.complete(slots, flexible: flexible, blockFinished: finished, asOf: asOf)
        let current = finished ? nil : TrainingWeek.inProgress(slots, flexible: flexible, blockFinished: false, asOf: asOf)
        let sets = snapshot.sets.filter { $0.countsAsHardSet && $0.mesoKey == mesoKey && $0.sessionDate <= asOf }
        let touched = Set(sets.map(\.weekIndex)).union(records.filter { happened($0) || $0.isSkipped }.map(\.weekIndex))
        guard let last = touched.max() else { return [] }
        let byWeek = Dictionary(grouping: records, by: \.weekIndex)
        let setsByWeek = Dictionary(grouping: sets, by: \.weekIndex)
        let numbers = Set(byWeek.keys).union(setsByWeek.keys).filter { $0 <= last || $0 == current }.sorted()
        return numbers.map { n in
            let all = byWeek[n] ?? []
            // A Flexible pass is the program's sessions; on Fixed days a session the lifter added counts in its week too.
            let planned = flexible ? all.filter { !$0.isAddedByLifter } : all
            let first = (all.filter(happened).map(\.date).min() ?? all.map { $0.plannedDate ?? $0.date }.min()) ?? asOf
            var w = MuscleWeek(weekStart: first, sets: [:], directSets: [:], sessions: 0, isComplete: complete.contains(n), mesoWeek: n)
            for s in setsByWeek[n] ?? [] { w.credit(exerciseId: s.exerciseId, sets: 1, customShares: customShares) }
            w.sessions = Set((setsByWeek[n] ?? []).map(\.sessionKey)).count
            w.plannedSessions = planned.count
            w.completedSessions = planned.filter(happened).count
            w.hasDeload = all.contains { $0.isDeloadWeek || $0.isInsertedDeload }
            return w
        }
    }

    /// The average of each muscle's sets over `weeks`.
    static func averages(_ weeks: [MuscleWeek]) -> [FineMuscle: Double] {
        var out: [FineMuscle: Double] = [:]
        for m in FineMuscle.allCases {
            out[m] = weeks.isEmpty ? 0 : weeks.map { $0.sets[m] ?? 0 }.reduce(0, +) / Double(weeks.count)
        }
        return out
    }

    /// THE choice of weeks an average covers: the ones that count, all of them or the last `last`.
    static func countingWeeks(_ weeks: [MuscleWeek], last: Int? = nil) -> [MuscleWeek] {
        let counting = weeks.filter(\.counts)
        return last.map { Array(counting.suffix($0)) } ?? counting
    }

    /// One row per fine muscle: the average over `counted` weeks (the weeks that count after the exclusions), against the
    /// lifter's range. `series` are the per-week values of `elapsed` for the sparkline. Shared by `summary` (actual) and
    /// `PlannedVolume`, so a planned row and an actual row are the same formula.
    static func rows(counted: [MuscleWeek], elapsed: [MuscleWeek], ranges: [FineMuscle: MuscleSetRange]) -> [MuscleVolumeSummary.Row] {
        FineMuscle.allCases.map { m in
            let avg = counted.isEmpty ? 0 : counted.map { $0.sets[m] ?? 0 }.reduce(0, +) / Double(counted.count)
            let direct = counted.isEmpty ? 0 : counted.map { $0.directSets[m] ?? 0 }.reduce(0, +) / Double(counted.count)
            let r = ranges[m] ?? MuscleVolumeRanges.defaults[m] ?? MuscleSetRange(min: 0, max: 0)
            return .init(muscle: m, range: r, average: avg, directAverage: direct, status: status(avg, range: r),
                         series: elapsed.map { $0.sets[m] ?? 0 }, covered: elapsed.map { counted.contains($0) })
        }
    }

    static func status(_ sets: Double, range: MuscleSetRange) -> Status {
        sets < range.min ? .below : (sets > range.max ? .above : .within)
    }

    /// The label on a week in progress: `status`, except that nothing is "below" while the week is not over.
    static func soFarStatus(_ sets: Double, range: MuscleSetRange) -> Status? {
        let s = status(sets, range: range)
        return s == .below ? nil : s
    }
}
