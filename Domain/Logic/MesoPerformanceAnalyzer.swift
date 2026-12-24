// Domain/Logic/MesoPerformanceAnalyzer.swift
import Foundation
import SwiftData

// MARK: - Output Types

/// Performance verdict for a single exercise across the meso.
enum ExerciseVerdict {
    /// Load or e1RM increased meaningfully across the meso.
    case progressing
    /// Load or e1RM was flat — no meaningful change.
    case plateaued
    /// Load or e1RM declined over the meso.
    case declining
    /// Not enough data to assess (fewer than 2 sessions with this exercise).
    case insufficient
}

/// Weekly volume summary for the meso.
struct WeeklyVolumeSummary {
    let weekIndex: Int
    let totalVolume: Double      // sum(load × reps) across all completed sets
    let completedSets: Int
}

/// What an exercise's trend is measured on.
enum ExerciseTrendBasis: Equatable {
    /// e1RM of sets of 12 reps or fewer.
    case e1RM
    /// Fewer than two comparable e1RM sessions: the best load at matched reps (at least this many).
    case loadAtReps(Int)
    /// Bodyweight lift with no body weight on the profile: reps per set.
    case reps
    case none
}

/// Per-exercise summary across the full meso.
struct ExercisePerformanceSummary {
    let exerciseId: String
    let exerciseName: String
    let primaryMuscle: String?

    /// e1RM per session, in chronological order.
    let e1rmBySession: [(weekIndex: Int, date: Date, e1rm: Double)]

    /// Best e1RM achieved this meso (sets of 12 reps or fewer only).
    let peakE1RM: Double?

    /// The block's best set, load x reps (a lift is only ever compared with itself, never ranked against another).
    let bestSet: BestSet?

    /// What the trend (and the verdict) was measured on, and its change across the block's sessions within this lift (the fitted line, first -> last exposure).
    let trendBasis: ExerciseTrendBasis
    /// The Theil-Sen trend across the block: what the verdict (and the starting-load gating of the next block) reads.
    let trendChange: Double?
    /// The % the By-exercise row SHOWS: the first exposure against the median of the last three exposures (`blockChange(of:)`).
    let blockChange: Double?
    /// How many of the latest exposures sit within the verdict band of the latest one (the lift has been flat for that many sessions).
    let flatForLast: Int

    /// Load used in the first session this meso.
    let openingLoad: Double?

    /// Load used in the last session this meso.
    let closingLoad: Double?

    /// Performance verdict across the meso.
    let verdict: ExerciseVerdict

    /// A bodyweight lift with no body weight on the profile has no load to rate: it is judged on reps instead.
    let repsBased: Bool

    /// Mean reps per working set in the first / last session this meso (reps-based lifts).
    let openingReps: Double?
    let closingReps: Double?

    /// At least one record event of `PersonalRecords.events` falls in this block for this lift (a strict improvement on every session dated before it).
        let isPR: Bool

        /// The lift's baseline event (first-ever trained session) is in this block and no record follows it within the block.
        let isNew: Bool

        /// Total completed sets for this exercise across the meso.
        let totalSets: Int

        /// Total completed reps for this exercise across the meso.
        let totalReps: Int

        /// Total volume (load × reps) for this exercise across the meso.
        let totalVolume: Double

        /// Card only: set for a bodyweight lift with no added load in the block (every working set at load 0). The card shows reps (best
        /// "BW × reps", total reps, the reps-per-set trend) instead of numbers that are only the profile body weight. Never read by the
        /// engine: `verdict`, `trendChange` and `flatForLast` above are unchanged and still gate the next block.
        var repsCard: RepsCard? = nil
}

/// The By-exercise card's reps view of a bodyweight lift with no added load.
struct RepsCard: Equatable {
    /// Per session, the mean reps of the first N logged sets in set order, N = the planned set count (`meanRepsOfPlannedSets`); deload
    /// weeks and reduced sessions out, as for every trend.
    let meanRepsBySession: [Double]
    /// The trend of `meanRepsBySession` (like with like across wave letters), the same measure the verdict uses for any lift.
    let trendChange: Double?
    let blockChange: Double?
    let flatForLast: Int
    /// The chip: the analyzer's verdict rule applied to `trendChange`.
    let verdict: ExerciseVerdict
    /// The most reps in any set of the block (not `BestSetRule.best`, which prefers a set of 12 reps or fewer and so could name a short
    /// extra set when the lifter did 15).
    let bestReps: Int?
}

/// Full end-of-meso analysis result.
struct MesoAnalysis {
    let mesoName: String
    let totalWeeks: Int
    let completedSessions: Int
    let totalVolume: Double
    let totalSets: Int
    let totalReps: Int

    /// Record-setting sessions: distinct sessions of this meso that beat a lift's earlier record (a PR event of
    /// `PersonalRecords`; a lift's first-ever session is a baseline, not a record). The same count as the comparison card's
    /// "Record-setting sessions". NOT the number of lifts with a PR chip (`exerciseSummaries` isPR).
    let recordSessions: Int

    /// Volume per week — used for the ramp chart.
    let weeklyVolume: [WeeklyVolumeSummary]

    /// Per-exercise summaries, sorted by primary muscle then exercise name.
    let exerciseSummaries: [ExercisePerformanceSummary]

    /// Overall meso verdict — derived from exercise verdicts.
    var overallVerdict: ExerciseVerdict {
        let verdicts = exerciseSummaries.map { $0.verdict }
        let progressing = verdicts.filter { $0 == .progressing }.count
        let declining = verdicts.filter { $0 == .declining }.count
        let total = verdicts.filter { $0 != .insufficient }.count
        guard total > 0 else { return .insufficient }
        if Double(progressing) / Double(total) >= 0.6 { return .progressing }
        if Double(declining) / Double(total) >= 0.5 { return .declining }
        return .plateaued
    }

    /// The narrative for a meso still in progress: where the block stands, then what the numbers say SO FAR (no end-of-block
    /// phrasing). `verdictNarrative` stays for a completed meso.
    /// `status` is `MesoRemaining.statusLine` (the same text the "What's next?" card leads with).
    func inProgressNarrative(status: String) -> String {
        let head = status + "."
        switch overallVerdict {
        case .progressing: return head + " So far load is moving on most exercises and your e1RM trend is positive."
        case .plateaued: return head + " So far performance is holding steady across the block."
        case .declining: return head + " So far performance is dropping on several exercises; keep an eye on recovery."
        case .insufficient: return head + " Not enough completed sessions yet to assess this meso."
        }
    }

    /// Coach-written narrative for the overall verdict (a COMPLETED meso).
    var verdictNarrative: String {
        switch overallVerdict {
        case .progressing:
            return "Strong meso. Load moved on most exercises and your e1RM trend was positive. You've built capacity — carry that into the next block."
        case .plateaued:
            return "Solid execution. Performance held steady across the meso. This is normal mid-program — the next block will give you room to climb again."
        case .declining:
            return "Fatigue accumulated this meso. Performance dropped on several exercises. A maintenance or deload phase before the next accumulation block is the right call."
        case .insufficient:
            return "Not enough completed sessions to assess this meso."
        }
    }
}

// MARK: - Analyzer

enum MesoPerformanceAnalyzer {

    /// A finished item's own suggested load, when nothing was logged: never for a bodyweight item (its plan load, if any, is an old phantom).
    static func planLoadFallback(_ item: SessionItem?) -> Double? {
        guard let item, item.suggestedLoad > 0, !ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId) else { return nil }
        return item.suggestedLoad
    }

    /// The load an item is represented by in an opening / closing comparison: its first logged BACK-OFF row. A top
    /// set sits at the tail and is heavier by design, so reading it as "the load" would compare a top set in one
    /// session with a back-off in another. Only an item with no logged back-off row falls back to its first logged
    /// row (a top row); nil when nothing was logged. For an item with no top set this is the first logged load, as
    /// it always was.
    static func representativeLoad(of item: SessionItem) -> Double? {
        let logged = item.actualLoads.indices.filter { item.actualLoads[$0] > 0 }
        if let back = logged.first(where: { !item.isTopRow($0) }) { return item.actualLoads[back] }
        return logged.first.map { item.actualLoads[$0] }
    }

    /// The trend of a series across a block's exposures: the Theil-Sen line (the slope is the MEDIAN of the slopes between every pair of
    /// exposures, the intercept the median of value - slope x exposure number), and the change it makes from the first exposure to the
    /// last, as a share of where the line starts. Every exposure counts and a stray session barely moves the median, so one noisy opening,
    /// middle or closing session no longer decides the chip. With two exposures the line is the two points (first vs last, as before).
    /// Nil with fewer than two values or a line that starts at or below 0.
    static func trendChange(of values: [Double]) -> Double? {
        let n = values.count
        guard n >= 2 else { return nil }
        var slopes: [Double] = []
        for i in 0..<n { for j in (i + 1)..<n { slopes.append((values[j] - values[i]) / Double(j - i)) } }
        let slope = median(slopes)
        let start = median(values.enumerated().map { $0.element - slope * Double($0.offset) })
        guard start > 0 else { return nil }
        return slope * Double(n - 1) / start
    }

    private static func median(_ xs: [Double]) -> Double {
        let s = xs.sorted(), m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }

    /// The change the row shows: the first exposure against the median of the last three (fewer when the block has fewer: never the first
    /// exposure itself, so two exposures read first vs last). Display only; the verdict stays on the Theil-Sen trend.
    static func blockChange(of values: [Double]) -> Double? {
        let n = values.count
        guard n >= 2, values[0] > 0 else { return nil }
        let recent = median(Array(values.suffix(min(3, n - 1))))
        return (recent - values[0]) / values[0]
    }

    /// How many of the most recent exposures (the latest included) are within the verdict band of the latest one.
    static func flatForLast(_ values: [Double]) -> Int {
        guard let last = values.last, last > 0 else { return 0 }
        var k = 0
        for v in values.reversed() { if abs(v - last) / last <= verdictThreshold { k += 1 } else { break } }
        return k
    }

    /// Progressing / Declining at +/-3% or more of trend, else Holding. Nil change: not enough to say.
    static let verdictThreshold = 0.03

    /// The wave letter an exposure was trained at (nil: no letter, or a deload).
    static func waveLetter(of item: SessionItem) -> String? {
        guard let w = item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased(), !w.isEmpty, w != "deload" else { return nil }
        return w
    }

    /// The trend of a lift's per-exposure series. In a wave block the waves are not the same workout (A, B and C ask for different
    /// reps), so only exposures of the SAME letter are compared: the trend is the median of the per-letter trends (letters with two or more
    /// exposures), and the series the row shows is the longest same-letter one. A lift with no same-letter pair has no trend (nil).
    /// Outside a wave block the whole series is one line, as always.
    static func likeWithLikeTrend(_ points: [(letter: String?, value: Double)], waveBlock: Bool) -> (change: Double?, shown: [Double]) {
        let all = points.map(\.value)
        guard waveBlock else { return (trendChange(of: all), all) }
        var groups: [String: [Double]] = [:]
        var order: [String] = []
        for p in points {
            let key = p.letter ?? "-"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(p.value)
        }
        let pairs = order.compactMap { groups[$0] }.filter { $0.count >= 2 }
        guard !pairs.isEmpty else { return (nil, []) }
        let changes = pairs.compactMap { trendChange(of: $0) }
        guard !changes.isEmpty else { return (nil, []) }
        return (median(changes), pairs.max(by: { $0.count < $1.count }) ?? [])
    }

    /// The lift's most recent decision was an increase: its last exposure carried a heavier load than the one before it, or it
    /// closed with a next load above the one it lifted. Such a lift is never read as Declining.
    static func lastDecisionWasIncrease(_ items: [SessionItem]) -> Bool {
        guard let last = items.last, let lastLoad = representativeLoad(of: last) else { return false }
        if let next = last.nextSuggestedLoad, next > lastLoad { return true }
        guard items.count >= 2, let prev = representativeLoad(of: items[items.count - 2]) else { return false }
        return lastLoad > prev
    }

    /// Analyze a completed or near-complete meso block.
    ///
    /// - Parameters:
    ///   - meso: The meso block to analyze.
    ///   - allPriorSessions: Sessions from previous mesos — used for PR detection.
    /// - Returns: A `MesoAnalysis` if there are enough completed sessions, nil otherwise.
    /// The reps card's per-session value: the mean reps of the first N logged sets in set order, N = the planned set count
    /// (`effectivePrescribedSets`), so an extra short set added after the plan does not drag the session down. A planned count of 0
    /// uses every logged set. Nil when no set was logged.
    static func meanRepsOfPlannedSets(_ item: SessionItem) -> Double? {
        let logged = (0..<min(item.actualLoads.count, item.actualReps.count)).map { item.actualReps[$0] }.filter { $0 > 0 }
        let planned = item.effectivePrescribedSets
        let used = planned > 0 ? Array(logged.prefix(planned)) : logged
        return used.isEmpty ? nil : Double(used.reduce(0, +)) / Double(used.count)
    }

    /// The reps card's chip: the verdict rule on the reps trend, except that Declining stands only when the most recent session's value
    /// (`meanRepsOfPlannedSets`) is below that item's rep floor (`repMin`, else `targetReps`). A lifter who drops from 12 to 10 reps on a
    /// target of 10 is still on target: Holding, the same way a loaded lift whose latest decision was an increase reads Holding (the chip
    /// changes, the % line keeps the trend). An item with no rep target keeps the rule as it is.
    static func repsCardVerdict(trend: Double?, items: [SessionItem]) -> ExerciseVerdict {
        let v = verdict(for: trend, items: items)
        guard v == .declining,
              let latest = items.last(where: { meanRepsOfPlannedSets($0) != nil }), let value = meanRepsOfPlannedSets(latest),
              let floor = repFloor(of: latest) else { return v }
        return value < Double(floor) ? .declining : .plateaued
    }

    /// An item's planned minimum reps: `repMin`, else `targetReps`; nil when it has no rep target.
    static func repFloor(of item: SessionItem) -> Int? {
        if let m = item.repMin, m > 0 { return m }
        return item.targetReps > 0 ? item.targetReps : nil
    }

    /// The verdict rule: a trend of +3% or more is Progressing, -3% or less Declining (Holding when the latest decision was an
    /// increase), else Holding; no trend is Insufficient.
    static func verdict(for delta: Double?, items: [SessionItem]) -> ExerciseVerdict {
        guard let delta else { return .insufficient }
        if delta >= Self.verdictThreshold { return .progressing }
        if delta <= -Self.verdictThreshold {
            // A lift whose latest decision was an increase is never Declining.
            return Self.lastDecisionWasIncrease(items) ? .plateaued : .declining
        }
        return .plateaued
    }

    static func analyze(
        meso: MesoBlock,
        allPriorSessions: [Session],
        bodyWeight: Double? = nil
    ) -> MesoAnalysis? {
        // A bodyweight lift is rated at the lifter's body weight (the same rule as every other screen: the P1 definition);
        // 0 means "no load to rate": the lift is counted by reps only.
        func effective(_ load: Double, _ item: SessionItem) -> Double {
            if load > 0 { return load }
            if ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId), let bw = bodyWeight, bw > 0 { return bw }
            return 0
        }
        func isBW(_ item: SessionItem) -> Bool { ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId) }
        let completedSessions = meso.sessions
            .filter { $0.status == .completed }
            .sorted { $0.date < $1.date }

        guard !completedSessions.isEmpty else { return nil }

        // MARK: - Totals

        // Working sets only (WorkingSetFilter via ItemStats: no warm-ups, skipped rows or rest-pause / drop add-ons) at the
        // effective load: the same sets the By-exercise rows count. The header covers every completed session of the block
        // (deload weeks included); the rows leave deload weeks out of their trends but count the same kind of set.
        var totalVolume: Double = 0
        var totalSets = 0
        var totalReps = 0
        var volumeByWeek: [Int: (volume: Double, sets: Int)] = [:]
        for session in completedSessions {
            var weekVolume: Double = 0
            var weekSets = 0
            for item in session.items {
                let st = AnalyticsEngine.ItemStats.of(item, bodyWeight: bodyWeight)
                totalVolume += st.volume; totalSets += st.sets; totalReps += st.reps
                weekVolume += st.volume; weekSets += st.sets
            }
            let existing = volumeByWeek[session.weekIndex] ?? (0, 0)
            volumeByWeek[session.weekIndex] = (existing.volume + weekVolume, existing.sets + weekSets)
        }

        let weeklyVolume = volumeByWeek.keys.sorted().map { week in
            WeeklyVolumeSummary(
                weekIndex: week,
                totalVolume: volumeByWeek[week]!.volume,
                completedSets: volumeByWeek[week]!.sets
            )
        }

        // MARK: - Per-exercise analysis

        // Deload weeks are excluded from per-exercise load/e1RM/verdict
        // computation (not from the top-level completedSessions.isEmpty
        // "any data at all" gate above) — a deload week's necessarily-lower
        // load isn't a real performance data point, and including it as
        // "last" can flip a genuinely progressing meso to a false declining
        // verdict via the first-vs-last delta below.
        // A reduced session (illness) is no performance data point either: it never enters a lift's trend, verdict, peak or PR.
        let nonDeloadCompletedSessions = completedSessions.filter { !$0.isDeloadWeek && $0.countsAsPerformance }

        // Collect all exercise IDs that appeared in this meso
        var exerciseIds: [String] = []
        var seenIds = Set<String>()
        for session in nonDeloadCompletedSessions {
            for item in session.items {
                let canonical = ExerciseCatalog.canonicalExerciseId(for: item.exerciseId)
                if !seenIds.contains(canonical) {
                    seenIds.insert(canonical)
                    exerciseIds.append(canonical)
                }
            }
        }

        // PR / New badges come from the one PR evaluator, `PersonalRecords.events` (the same events the Record-setting sessions count and
        // the CSV read), computed over every session we were given plus this block's. An event only compares a session with the sessions
        // DATED BEFORE it, so later blocks never count as prior; maintenance blocks are history like any other.
        let eventSnapshot = SetRecordBuilder.build(sessions: allPriorSessions + meso.sessions, bodyWeight: bodyWeight)
        let events = PersonalRecords.events(from: eventSnapshot.sets)
        let mesoKeys = Set(meso.sessions.map { $0.id?.uuidString ?? "\($0.persistentModelID)" })
        let mesoEvents = events.filter { mesoKeys.contains($0.sessionKey) }

        var exerciseSummaries: [ExercisePerformanceSummary] = []

        for exerciseId in exerciseIds {
            // Collect sessions containing this exercise, chronologically
            // (deload weeks already excluded above).
            let sessionsWithExercise: [(session: Session, item: SessionItem)] = nonDeloadCompletedSessions.compactMap { session in
                guard let item = session.items.first(where: {
                    ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == exerciseId
                }) else { return nil }
                return (session, item)
            }

            guard sessionsWithExercise.count >= 1 else { continue }

            // A lift trained at wave letters throughout (A / B / C) is compared with the same letter only (`likeWithLikeTrend`). A lift
            // with any letterless exposure is the same every week (waveless, or converted by "Make every week the same": letterless
            // sessions beside the "a" ones from before): letters are ignored and every exposure compares.
            let waveBlock = sessionsWithExercise.allSatisfy { Self.waveLetter(of: $0.item) != nil }

            // Working rows per session. Warm-ups are excluded: a row counts only if its load is >= 50% of that session's own
            // max load for this exercise (the threshold CoachingEngine uses), else a light high-rep warm-up could win.
            struct Row { let load: Double; let reps: Int }
            var rowsBySession: [(weekIndex: Int, date: Date, rows: [Row], letter: String?)] = []
            for (session, item) in sessionsWithExercise {
                let setCount = min(item.actualLoads.count, item.actualReps.count)
                let sessionMaxLoad = (0..<setCount)
                    .map { effective(item.actualLoads[$0], item) }
                    .filter { $0 > 0 }
                    .max() ?? 0
                var rows: [Row] = []
                for idx in 0..<setCount {
                    let load = effective(item.actualLoads[idx], item)
                    let reps = item.actualReps[idx]
                    guard load > 0, reps > 0, load >= 0.50 * sessionMaxLoad else { continue }
                    rows.append(Row(load: load, reps: reps))
                }
                if !rows.isEmpty { rowsBySession.append((session.weekIndex, session.date, rows, Self.waveLetter(of: item))) }
            }

            // e1RM only from sets of 12 reps or fewer (BestSetRule): a 20-rep set does not predict a 1RM.
            var e1rmBySession: [(weekIndex: Int, date: Date, e1rm: Double)] = []
            var e1rmPoints: [(letter: String?, value: Double)] = []
            for s in rowsBySession {
                let peak = s.rows.map { BestSetRule.e1RM(load: $0.load, reps: $0.reps) }.max() ?? 0
                if peak > 0 { e1rmBySession.append((s.weekIndex, s.date, peak)); e1rmPoints.append((s.letter, peak)) }
            }
            let peakE1RM = e1rmBySession.map { $0.e1rm }.max()
            let allRows = rowsBySession.flatMap { $0.rows }
            let bestSet = BestSetRule.best(of: allRows.map { (load: $0.load, reps: $0.reps) })

            // The trend, within this one lift: e1RM first -> last. When e1RM has no two comparable sessions (no set of 12 reps or fewer, or
            // only one session with one), the lift is compared at matched reps instead: the best load lifted for at least the reps of the
            // closing session's heaviest set. Fewer than two comparable sessions there too: no trend.
            var trendBasis: ExerciseTrendBasis = .none
            var trendChange: Double? = nil
            var shownSeries: [Double] = []
            if !e1rmBySession.isEmpty {
                trendBasis = .e1RM
                let t = Self.likeWithLikeTrend(e1rmPoints, waveBlock: waveBlock)
                shownSeries = t.shown
                trendChange = t.change
            }
            if trendChange == nil, let closing = rowsBySession.last?.rows.max(by: { ($0.load, $0.reps) < ($1.load, $1.reps) }) {
                let points = rowsBySession.map { (letter: $0.letter, value: BestSetRule.bestLoad(atLeast: closing.reps, in: $0.rows.map { (load: $0.load, reps: $0.reps) })) }.filter { $0.value > 0 }
                let t = Self.likeWithLikeTrend(points, waveBlock: waveBlock)
                if trendBasis == .none || t.change != nil {
                    trendBasis = .loadAtReps(closing.reps)
                    shownSeries = t.shown
                    trendChange = t.change
                }
            }

            // Opening and closing loads
            let openingLoad: Double? = {
                let first = sessionsWithExercise.first?.item
                return first.flatMap { representativeLoad(of: $0) } ?? (planLoadFallback(first))
                    ?? (first.map { effective(0, $0) }.flatMap { $0 > 0 ? $0 : nil })
            }()

            let closingLoad: Double? = {
                let last = sessionsWithExercise.last?.item
                return last.flatMap { representativeLoad(of: $0) } ?? (planLoadFallback(last))
                    ?? (last.map { effective(0, $0) }.flatMap { $0 > 0 ? $0 : nil })
            }()

            // A bodyweight lift with no body weight set has no load to rate: judge it on mean reps per working set.
            let repsBased = allRows.isEmpty && sessionsWithExercise.contains { isBW($0.item) }
            func meanReps(_ item: SessionItem) -> Double? {
                let reps = (0..<min(item.actualLoads.count, item.actualReps.count)).map { item.actualReps[$0] }.filter { $0 > 0 }
                return reps.isEmpty ? nil : Double(reps.reduce(0, +)) / Double(reps.count)
            }
            let repPoints: [(letter: String?, value: Double)] = repsBased
                ? sessionsWithExercise.compactMap { pair in meanReps(pair.item).map { (letter: Self.waveLetter(of: pair.item), value: $0) } } : []
            let repSeries = repPoints.map(\.value)
            let openingReps = repSeries.first, closingReps = repSeries.last
            let repsTrend = Self.likeWithLikeTrend(repPoints, waveBlock: waveBlock)
            let repsChange: Double? = repsTrend.change
            let seriesShown = repsBased ? repsTrend.shown : shownSeries

            // Verdict: the trend across every session of the block (`trendChange(of:)`), +-3%.
            let verdict = Self.verdict(for: repsBased ? repsChange : trendChange, items: sessionsWithExercise.map(\.item))

            // Card only: a bodyweight lift with no added load anywhere in the block reads in reps on its card (the verdict above is untouched).
            let noAddedLoad = sessionsWithExercise.allSatisfy { pair in
                isBW(pair.item) && !(0..<min(pair.item.actualLoads.count, pair.item.actualReps.count)).contains {
                    pair.item.actualReps[$0] > 0 && pair.item.actualLoads[$0] > 0
                }
            }
            let repsCard: RepsCard? = noAddedLoad ? {
                let points = sessionsWithExercise.compactMap { pair in
                    Self.meanRepsOfPlannedSets(pair.item).map { (letter: Self.waveLetter(of: pair.item), value: $0) }
                }
                let t = Self.likeWithLikeTrend(points, waveBlock: waveBlock)
                let allReps = sessionsWithExercise.flatMap { pair in
                    (0..<min(pair.item.actualLoads.count, pair.item.actualReps.count)).map { pair.item.actualReps[$0] }.filter { $0 > 0 }
                }
                return RepsCard(
                    meanRepsBySession: points.map(\.value),
                    trendChange: t.change,
                    blockChange: Self.blockChange(of: t.shown),
                    flatForLast: Self.flatForLast(t.shown),
                    verdict: Self.repsCardVerdict(trend: t.change, items: sessionsWithExercise.map(\.item)),
                    bestReps: allReps.max()
                )
            }() : nil


            // PR detection: the events of this block for this lift. PR = at least one record event in the block. New = the lift's
            // baseline (first-ever trained session) is in this block and no record follows it here. Otherwise no badge.
            let liftEvents = mesoEvents.filter { $0.exerciseId == exerciseId }
            let isPR: Bool = liftEvents.contains { !$0.isBaseline }
            let isNew: Bool = !isPR && liftEvents.contains { $0.isBaseline }

            // Display name and muscle
            let catalog = ExerciseCatalog.all.first { $0.id == exerciseId }
                        let snapshotName = sessionsWithExercise.first?.item.exerciseNameSnapshot?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                        guard catalog != nil || snapshotName != nil else { continue }
                        let displayName = catalog?.name ?? snapshotName ?? exerciseId
            let primaryMuscle = catalog?.primaryMuscle.rawValue.capitalized

            // Per-exercise totals: working sets only (WorkingSetFilter via ItemStats): no warm-ups, skipped rows or rest-pause /
            // drop add-ons, at the effective load. The same sets the weekly-sets-by-muscle section counts.
            var exSets = 0
            var exReps = 0
            var exVolume: Double = 0
            for (_, item) in sessionsWithExercise {
                let st = AnalyticsEngine.ItemStats.of(item, bodyWeight: bodyWeight)
                exSets += st.sets
                exReps += st.reps
                exVolume += st.volume
            }

                        exerciseSummaries.append(ExercisePerformanceSummary(
                            exerciseId: exerciseId,
                            exerciseName: displayName,
                            primaryMuscle: primaryMuscle,
                            e1rmBySession: e1rmBySession,
                            peakE1RM: peakE1RM,
                            bestSet: bestSet,
                            trendBasis: repsBased ? .reps : trendBasis,
                            trendChange: repsBased ? repsChange : trendChange,
                            blockChange: Self.blockChange(of: seriesShown),
                            flatForLast: Self.flatForLast(seriesShown),
                            openingLoad: openingLoad,
                            closingLoad: closingLoad,
                            verdict: verdict,
                            repsBased: repsBased,
                            openingReps: openingReps,
                            closingReps: closingReps,
                            isPR: isPR,
                            isNew: isNew,
                            totalSets: exSets,
                            totalReps: exReps,
                            totalVolume: exVolume,
                            repsCard: repsCard
                        ))
        }

        // Sort by primary muscle then name
        exerciseSummaries.sort {
            if $0.primaryMuscle != $1.primaryMuscle {
                return ($0.primaryMuscle ?? "") < ($1.primaryMuscle ?? "")
            }
            return $0.exerciseName < $1.exerciseName
        }

        // Record-setting sessions: the PR events over everything up to the end of this meso, counted for this meso's sessions.
        let recordSessions = Set(mesoEvents.filter { !$0.isBaseline }.map(\.sessionKey)).count

        return MesoAnalysis(
            mesoName: meso.name,
            totalWeeks: meso.totalWeeks ?? weeklyVolume.count,
            completedSessions: completedSessions.count,
            totalVolume: totalVolume,
            totalSets: totalSets,
            totalReps: totalReps,
            recordSessions: recordSessions,
            weeklyVolume: weeklyVolume,
            exerciseSummaries: exerciseSummaries
        )
    }
}



/// What a By-exercise card's chip and % line read: the lift's own trend, or the reps trend of a bodyweight lift with no added load.
struct CardTrend {
    let verdict: ExerciseVerdict
    let basis: ExerciseTrendBasis
    let trendChange: Double?
    let blockChange: Double?
    let flatForLast: Int

    /// The row shows the same measure as its chip: the Theil-Sen trend. The one exception is a Holding chip whose level change (the first
    /// exposure against the median of the last three) is above +3%: an early step, then a plateau.
    var showsFlatAfterRise: Bool {
        verdict == .plateaued && (blockChange ?? 0) > MesoPerformanceAnalyzer.verdictThreshold && flatForLast >= 2
    }

    /// The number the row's % line displays: the level change for the flat-after-rise form, else the Theil-Sen trend.
    var shownChange: Double? { showsFlatAfterRise ? blockChange : trendChange }

    /// The % line of a By-exercise row. Progressing / Declining (and any other case): the Theil-Sen %, "+6.2% e1RM", in step with the chip.
    /// Holding with a level change above +3%: "+17.1% this block · flat for the last 5 sessions".
    func changeLine(basisLabel: String) -> String? {
        guard let change = shownChange else { return nil }
        let pct = String(format: "%+.1f%%", change * 100)
        if showsFlatAfterRise { return "\(pct) this block · flat for the last \(flatForLast) sessions" }
        return "\(pct) \(basisLabel)"
    }
}

extension ExercisePerformanceSummary {
    /// The lift's own trend (what the verdict and the next block read).
    var ownTrend: CardTrend {
        CardTrend(verdict: verdict, basis: trendBasis, trendChange: trendChange, blockChange: blockChange, flatForLast: flatForLast)
    }

    /// What the card shows: the reps trend for a bodyweight lift with no added load, else the lift's own trend.
    var cardTrend: CardTrend {
        guard let r = repsCard else { return ownTrend }
        return CardTrend(verdict: r.verdict, basis: .reps, trendChange: r.trendChange, blockChange: r.blockChange, flatForLast: r.flatForLast)
    }

    var showsFlatAfterRise: Bool { ownTrend.showsFlatAfterRise }
    var shownChange: Double? { ownTrend.shownChange }
    func changeLine(basisLabel: String) -> String? { ownTrend.changeLine(basisLabel: basisLabel) }

    /// The card's "best" line: "best BW × 17" for a bodyweight lift with no added load, else "best 225 × 5" (nil when there is none).
    func cardBestText(unit: LoadUnit) -> String? {
        if let r = repsCard { return r.bestReps.map { "best BW × \($0)" } }
        if let best = bestSet { return "best \(LoadFormatter(unit: unit).compact(best.load)) × \(best.reps)" }
        if repsBased, let c = closingReps { return "\(String(format: "%.1f", c)) reps/set" }
        return nil
    }

    /// The card's totals line: "9 sets · 141 reps" for a bodyweight lift with no added load, else "9 sets · 25,380 lb" (nil with no sets).
    func cardTotalsText(unit: LoadUnit) -> String? {
        guard totalSets > 0 else { return nil }
        if repsCard != nil { return "\(LoadFormatter.grouped(totalSets)) sets · \(LoadFormatter.grouped(totalReps)) reps" }
        return "\(LoadFormatter.grouped(totalSets)) sets · \(LoadFormatter(unit: unit).volumeGrouped(totalVolume))"
    }
}
