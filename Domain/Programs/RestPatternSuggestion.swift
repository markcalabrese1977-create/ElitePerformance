import Foundation
import SwiftData

/// A starting point for a block's rest pattern, for the lifter to look at and confirm: nothing here writes anything.
///
/// One rest day goes between two neighbouring training days (the last and the first included) only when both train the same half of the
/// body AND about half or more of their muscle work is the same. Everything else gets none: how much rest a lifter wants for its own
/// sake is theirs to add.
enum RestPatternSuggestion {

    struct Suggestion: Equatable {
        let gaps: [Int]
        /// Why, one sentence a line.
        let reasons: [String]
        /// Why the lifter might turn on "No same body half on back-to-back days"; nil when there is no case for it, or it is on already.
        /// Words only: nothing here changes the switch.
        var switchAdvice: String? = nil
    }

    static let switchAdvice = "Your days alternate between upper and lower body. Turn on \"\(RestoreRestDaysText.switchTitle)\" to keep two upper or two lower days from landing back to back."

    /// Every day is clearly upper or clearly lower, and no two next to each other within the week are the same. The last day and next week's
    /// first are not looked at: the rest pattern decides what goes between them.
    static func alternatesHalves(_ days: [Day]) -> Bool {
        days.count > 1 && days.allSatisfy { $0.region != nil } && zip(days, days.dropFirst()).allSatisfy { $0.region != $1.region }
    }

    enum Region: String { case upper, lower }

    /// "About half or more" of the muscle work.
    static let sharedWork = 50

    /// One training day: its planned sets credited to each muscle by share.
    struct Day {
        let name: String
        var sets: [MuscleGroup: Double] = [:]

        /// Core and lower back work belongs to neither half.
        mutating func credit(_ shares: [FineMuscle: Double], sets count: Double) {
            for (m, share) in shares where m != .abs && m != .lowerBack { sets[m.coarseParent, default: 0] += share * count }
        }

        var total: Double { sets.values.reduce(0, +) }

        /// The half that gets at least two thirds of the work; nil for a day that trains both, or nothing known.
        var region: Region? {
            guard total > 0 else { return nil }
            let lower = sets.filter { [.quads, .hamstrings, .glutes, .calves].contains($0.key) }.values.reduce(0, +) / total
            return lower >= 2.0 / 3 ? .lower : lower <= 1.0 / 3 ? .upper : nil
        }

        /// The share of the two days' work that falls on the same muscles, in whole percent.
        func shared(with other: Day) -> Int {
            guard total > 0, other.total > 0 else { return 0 }
            return Int((sets.reduce(0) { $0 + min($1.value / total, (other.sets[$1.key] ?? 0) / other.total) } * 100).rounded())
        }

        /// The one test of two days wanting rest between them, for Suggest, the question before a first set and the Flexible layout: the
        /// same half of the body AND (the block's switch keeps the halves apart, OR about half or more of the same muscle work). A day that
        /// trains both halves never conflicts.
        func conflicts(with other: Day, keepingHalvesApart: Bool) -> Bool {
            region != nil && region == other.region && (keepingHalvesApart || shared(with: other) >= sharedWork)
        }
    }

    static func suggest(_ days: [Day], keepingHalvesApart: Bool = false) -> Suggestion {
        var gaps: [Int] = [], reasons: [String] = [], different = false
        for i in days.indices {
            let a = days[i], b = days[(i + 1) % days.count], work = a.shared(with: b)
            let rests = a.conflicts(with: b, keepingHalvesApart: keepingHalvesApart)
            gaps.append(rests ? 2 : 1)
            guard let half = a.region, b.region != nil else { continue }       // said below, once a day
            guard half == b.region else { different = true; continue }
            reasons.append("\(a.name), then \(b.name): both \(half.rawValue) body, " + (!rests
                ? "but only about \(work)% of their muscle work is the same, so no rest day."
                : work >= sharedWork ? "and about \(work)% of their muscle work is the same, so 1 rest day between them."
                : "which this block keeps off back-to-back days, so 1 rest day between them."))
        }
        if different { reasons.append("\(reasons.isEmpty ? "Neighbouring days" : "The other neighbouring days") train different halves of the body, so no rest day.") }
        for d in days where d.region == nil {
            reasons.append(d.total > 0 ? "\(d.name) trains both halves of the body, so no rest day is suggested around it."
                                       : "\(d.name) has no exercises with a known muscle, so no rest day is suggested around it.")
        }
        return Suggestion(gaps: gaps, reasons: reasons, switchAdvice: !keepingHalvesApart && alternatesHalves(days) ? switchAdvice : nil)
    }

    /// For `meso`, from the program sessions still to be done (all of a day's, when none of that day is left). Sessions the lifter added
    /// have no place in the program and don't count. nil when the block has no pattern its sessions fit.
    /// `keepingHalvesApart`: the switch as the lifter has it on screen; nil reads the block's.
    static func suggest(for meso: MesoBlock, keepingHalvesApart: Bool? = nil, context: ModelContext) -> Suggestion? {
        guard let count = meso.dayGaps?.count, let names = BlockReschedule.dayNames(meso) else { return nil }
        let program = BlockReschedule.program(of: meso)
        guard let slots = BlockReschedule.slots(of: program, days: count) else { return nil }
        let credit = credits(context: context)
        return suggest((0..<count).map { n in
            let all = program.indices.filter { slots[$0] == n }.map { program[$0] }, left = all.filter(BlockReschedule.isUnstarted)
            var day = Day(name: names[n])
            credit((left.isEmpty ? all : left).flatMap(\.items), &day)
            return day
        }, keepingHalvesApart: keepingHalvesApart ?? meso.keepsHalvesApart)
    }

    /// Credits `items` to a day's muscles by share, the lifter's own exercises included.
    static func credits(context: ModelContext) -> (_ items: [SessionItem], _ day: inout Day) -> Void {
        let credit = liftCredits(context: context)
        return { items, day in credit(items.map { ($0.exerciseId, $0.targetSets) }, &day) }
    }

    /// `credits`, for lifts given as an exercise and its planned sets.
    static func liftCredits(context: ModelContext) -> (_ lifts: [(exerciseId: String, sets: Int)], _ day: inout Day) -> Void {
        let customs = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        let mapped = MuscleVolume.customShares(from: customs)
        // An unmapped custom still says which group it trains.
        let coarse = Dictionary(customs.map { ($0.id, MuscleGroup(rawValue: $0.primaryMuscleRaw).flatMap(FineMuscle.primary(forCoarse:))) }, uniquingKeysWith: { a, _ in a })
        return { lifts, day in
            for i in lifts {
                let shares = ExerciseMuscleShares.shares(for: i.exerciseId) ?? mapped[i.exerciseId] ?? (coarse[i.exerciseId] ?? nil).map { [$0: 1.0] }
                if let shares { day.credit(shares, sets: Double(i.sets)) }
            }
        }
    }

    /// Each session as a training day, by the measure above.
    static func days(context: ModelContext) -> (Session) -> Day {
        let credit = credits(context: context)
        return { session in
            var day = Day(name: "")
            credit(session.items, &day)
            return day
        }
    }
}
