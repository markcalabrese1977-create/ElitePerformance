// Domain/Analytics/BlockSetsPerMuscle.swift
import Foundation

/// Weekly planned sets per muscle of one block (the active block or a scheduled one), week by week.
///
/// The same per-set credit the weekly-volume analytics use (`MuscleWeek.credit`): a built-in exercise is credited through
/// `ExerciseMuscleShares` (primary 1.0, synergists by the graded 0.25 / 0.5 table), a custom exercise through the mapping the
/// lifter (or the loader, when it created the exercise) set; an exercise with neither is counted as unmapped and credited to no
/// muscle. Two numbers per muscle: DIRECT sets (exercises whose primary mover it is) and sets WEIGHTED by the table (direct sets plus
/// each synergist's share). Skipped sessions are left out; a week with a deload session is marked.
enum BlockSetsPerMuscle {

    struct Week: Equatable, Identifiable {
        let index: Int
        let isDeload: Bool
        let direct: [FineMuscle: Double]
        let weighted: [FineMuscle: Double]
        /// Sets of exercises with no mapping, by exercise id: in no muscle's numbers.
        let unmapped: [String: Double]
        var id: Int { index }
        var unmappedSets: Double { unmapped.values.reduce(0, +) }
    }

    static func weeks(of block: MesoBlock, customs: [CustomExercise]) -> [Week] {
        let shares = MuscleVolume.customShares(from: customs)
        let byWeek = Dictionary(grouping: block.sessions.filter { $0.skippedAt == nil }, by: \.weekIndex)
        return byWeek.keys.sorted().map { w in
            let sessions = byWeek[w] ?? []
            var week = MuscleWeek(weekStart: Date(timeIntervalSince1970: Double(w) * 7 * 86_400), sets: [:], directSets: [:],
                                  sessions: sessions.count, isComplete: true)
            for s in sessions { for i in s.items { week.credit(exerciseId: i.exerciseId, sets: Double(i.targetSets), customShares: shares) } }
            let deload = sessions.contains { $0.insertedDeload == true || $0.items.contains { $0.waveRaw?.lowercased() == "deload" } }
            return Week(index: w, isDeload: deload, direct: week.directSets, weighted: week.sets, unmapped: week.unmappedByExercise)
        }
    }

    /// Rows in the order the lifter reads them. "Back" is lats + upper back (+ lower back), as in a weekly set count.
    struct Row: Equatable, Identifiable {
        let name: String
        let direct: Double
        let weighted: Double
        var id: String { name }
    }

    static func rows(_ week: Week) -> [Row] {
        func sum(_ d: [FineMuscle: Double], _ ms: [FineMuscle]) -> Double { ms.reduce(0) { $0 + (d[$1] ?? 0) } }
        let groups: [(String, [FineMuscle])] = [
            ("Back", [.lats, .upperBack, .lowerBack]), ("Chest", [.chest]), ("Quads", [.quads]), ("Biceps", [.biceps]),
            ("Hamstrings", [.hamstrings]), ("Triceps", [.triceps]), ("Calves", [.calves]), ("Glutes", [.glutes]),
            ("Rear delts", [.rearDelts]), ("Side delts", [.sideDelts]), ("Front delts", [.frontDelts]), ("Abs", [.abs]),
            ("Forearms", [.forearms]), ("Adductors", [.adductors]),
        ]
        return groups.map { Row(name: $0.0, direct: sum(week.direct, $0.1), weighted: sum(week.weighted, $0.1)) }
            .filter { $0.direct > 0 || $0.weighted > 0 }
            .sorted { ($0.direct, $0.weighted) > ($1.direct, $1.weighted) }
    }
}
