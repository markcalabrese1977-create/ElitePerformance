// Domain/Analytics/AnalyticsScreens.swift
import Foundation

/// Weekly sets per muscle of a block: the average of its complete, counting weeks against the lifter's ranges (the last four on
/// Analytics, all of them on the Meso Summary), and the week in progress on its own.
struct MuscleVolumeSummary {
    struct Row: Identifiable {
        var id: FineMuscle { muscle }
        let muscle: FineMuscle
        let range: MuscleSetRange
        /// Weighted sets per week, averaged over the weeks that count (`averagedWeeks`).
        let average: Double
        /// Direct sets (exercises whose primary is this muscle), same weeks.
        let directAverage: Double
        let status: MuscleVolume.Status
        /// One value per week in `weeks` (oldest first), for the sparkline.
        let series: [Double]
        /// For each value of `series`: the average covers that week.
        let covered: [Bool]
    }
    struct Unmapped: Identifiable {
        let id: String
        let name: String
        /// Hard sets in the block, in no muscle's total.
        let sets: Int
        /// A saved custom exercise the mapping editor can open (false for an exercise that no longer exists).
        let isEditable: Bool
    }

    /// Each muscle's range, as the rows use it.
    var ranges: [FineMuscle: MuscleSetRange] { Dictionary(rows.map { ($0.muscle, $0.range) }, uniquingKeysWith: { a, _ in a }) }

    let blockName: String?
    /// Complete weeks of the block, oldest first (at most `sparklineWeeks` on Analytics).
    let weeks: [MuscleWeek]
    let rows: [Row]
    let unmapped: [Unmapped]
    /// How many weeks the averages cover: complete ones, neither under 70% adherence nor deload.
    let averagedWeeks: Int
    /// The week still being trained: in no average, and nothing is judged against a range until it is complete.
    var current: MuscleWeek? = nil
    /// The weeks are the block's meso weeks, not calendar weeks.
    var byMesoWeek: Bool { (weeks.first ?? current)?.mesoWeek != nil }
    var windowWeeks: [MuscleWeek] { Array(weeks.suffix(4)) }
    var isEmpty: Bool { weeks.isEmpty && current == nil }
    static let sparklineWeeks = 8
}

extension MuscleVolume {

    /// The summary for the lifter's current block as of `asOf`.
    /// - Parameters:
    ///   - mesoKey: the block to summarise (nil: the lifter's current block).
    ///   - wholeBlock: true averages every complete, counting week of the block (the Meso Summary); false the last four of them
    ///     (the Analytics tab). Nothing else differs.
    static func summary(snapshot: AnalyticsSnapshot, customs: [CustomExercise], profile: UserProfile?, asOf: Date,
                        mesoKey: String? = nil, wholeBlock: Bool = false) -> MuscleVolumeSummary {
        guard let meso = mesoKey ?? currentMesoKey(in: snapshot) else {
            return MuscleVolumeSummary(blockName: nil, weeks: [], rows: [], unmapped: [], averagedWeeks: 0)
        }
        let all = weekly(in: snapshot, mesoKey: meso, asOf: asOf, customShares: customShares(from: customs))
        let completeWeeks = all.filter(\.isComplete)
        let elapsed = wholeBlock ? completeWeeks : Array(completeWeeks.suffix(MuscleVolumeSummary.sparklineWeeks))
        let counted = countingWeeks(completeWeeks, last: wholeBlock ? nil : 4)
        let ranges = profile?.muscleSetRanges ?? MuscleVolumeRanges.defaults
        let rows = rows(counted: counted, elapsed: elapsed, ranges: ranges)
        // Unmapped: every exercise with hard sets in the block that has no built-in row and no saved mapping.
        let editable = Set(customs.map(\.id))
        let mapped = Set(customShares(from: customs).keys)
        var counts: [String: (name: String, sets: Int)] = [:]
        for s in snapshot.sets where s.countsAsHardSet && s.mesoKey == meso && s.sessionDate <= asOf {
            if ExerciseMuscleShares.shares(for: s.exerciseId) != nil || mapped.contains(s.exerciseId) { continue }
            counts[s.exerciseId, default: (s.exerciseName, 0)].sets += 1
        }
        let unmapped = counts.map { MuscleVolumeSummary.Unmapped(id: $0.key, name: $0.value.name, sets: $0.value.sets, isEditable: editable.contains($0.key)) }
            .sorted { ($1.sets, $0.name) < ($0.sets, $1.name) }
        return MuscleVolumeSummary(
            blockName: snapshot.sessions.first { $0.mesoKey == meso }?.mesoName, weeks: elapsed, rows: rows,
            unmapped: unmapped, averagedWeeks: counted.count, current: all.first { !$0.isComplete })
    }
}

extension AnalyticsEngine {

    /// Muscle volume for the current block (see `MuscleVolume.summary`).
    func muscleVolume(customs: [CustomExercise], profile: UserProfile?, asOf: Date = Date()) -> MuscleVolumeSummary {
        MuscleVolume.summary(snapshot: snapshot, customs: customs, profile: profile, asOf: asOf)
    }

    /// Stall flags (current block) for one lift, whatever its wave letter.
    func stalls(forExerciseId id: String, customs: [CustomExercise], profile: UserProfile?, asOf: Date = Date()) -> [Stall] {
        let unit = profile?.loadUnit ?? .lb
        let incrementLb = unit.toStoredLb(profile?.minLoadIncrement ?? UnitAwareRounding.defaultIncrement(unit: unit))
        let canonical = ExerciseCatalog.canonicalExerciseId(for: id)
        return StallDetector.stalls(
            in: snapshot, loadIncrementLb: incrementLb, asOf: asOf, unit: unit,
            maxLoad: { UserProfile.effectiveMaxLoad(for: $0, profile: profile, customExercises: customs) },
            isFixedLoad: { UserProfile.isProgressionExempt(exerciseId: $0, profile: profile) }
        ).filter { $0.exerciseId == canonical }
    }
}

extension Stall {
    /// Chip text for the exercise history sheet.
    var chipText: String {
        let letterText = letter.isEmpty ? "" : "\(letter.uppercased()): "
        switch status {
        case .stalled: return "\(letterText)Stalled: no new best in \(exposuresSinceBest) exposures"
        case .noLongerProgrammed: return "\(letterText)No longer programmed"
        }
    }
}

extension CustomExercise {
    /// Saves the lifter's fine mapping. The primary is always 1.0 and never also a synergist: a share on the primary is
    /// dropped, as are shares outside (0, 0.5] and unknown muscles. A nil primary clears the mapping (secondaries too).
    func setFineMapping(primary: FineMuscle?, secondary: [FineMuscle: Double]) {
        guard let primary else {
            fineMuscleRaw = nil
            fineSecondaryShares = nil
            return
        }
        fineMuscleRaw = primary.rawValue
        let clean = Dictionary(uniqueKeysWithValues: secondary
            .filter { $0.key != primary && $0.value > 0 && $0.value <= 0.5 }
            .map { ($0.key.rawValue, $0.value) })
        fineSecondaryShares = clean.isEmpty ? nil : clean
    }

    /// One-time cleanup of mappings saved before the editor dropped a share on the primary (or kept a share with no
    /// primary): rewrites the stored fields through `setFineMapping`. Returns true when something changed.
    @discardableResult
    func sanitizeFineMapping() -> Bool {
        let before = (fineMuscleRaw, fineSecondaryShares)
        let primary = fineMuscleRaw.flatMap(FineMuscle.init(rawValue:))
        var secondary: [FineMuscle: Double] = [:]
        for (k, v) in fineSecondaryShares ?? [:] { if let m = FineMuscle(rawValue: k) { secondary[m] = v } }
        if primary == nil && fineMuscleRaw != nil { fineMuscleRaw = nil }       // an unknown primary is no primary
        setFineMapping(primary: primary, secondary: secondary)
        return before.0 != fineMuscleRaw || before.1 != fineSecondaryShares
    }
}
