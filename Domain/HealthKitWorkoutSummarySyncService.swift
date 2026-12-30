import Foundation
import HealthKit
import SwiftData

/// Everything the workout sync reads from HealthKit, so it can be driven without a device.
/// Authorization is deliberately not part of this: the sync never asks for it and works with
/// whatever is already granted (see `HealthKitAuthorizationCoordinator`).
protocol HealthKitDataSource {
    func workoutCandidates(from start: Date, to end: Date) async throws -> [HKWorkout]
    /// The one workout with this id, or nil if Health no longer has it.
    func workout(id: UUID) async throws -> HKWorkout?
    /// Every resting-energy sample that touches the interval, whole; `BasalEnergy` takes the part inside it.
    func basalSamples(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample]
    func heartRateStats(from start: Date, to end: Date) async throws -> (avg: Double, max: Double)
    func heartRateSamples(from start: Date, to end: Date) async throws -> [HeartReading]
    func restingHeartRateAverage(endingAt end: Date, lookbackDays: Int) async throws -> Double?
    /// Throws when Health has no date of birth or access is denied.
    func dateOfBirthComponents() throws -> DateComponents
}

/// The reads a session can do without. Health has two errors that only say it has no value to give: nothing in the range
/// (the resting-heart-rate statistics query answers so), and a type it was never asked about. Both give nothing here; any
/// other error, such as a locked phone, is still a failed read.
extension HealthKitDataSource {
    func basalIfAny(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample] {
        do { return try await basalSamples(from: start, to: end) } catch where meansNoValue(error) { return [] }
    }
    func heartRateStatsIfAny(from start: Date, to end: Date) async throws -> (avg: Double, max: Double) {
        do { return try await heartRateStats(from: start, to: end) } catch where meansNoValue(error) { return (0, 0) }
    }
    func heartRateIfAny(from start: Date, to end: Date) async throws -> [HeartReading] {
        do { return try await heartRateSamples(from: start, to: end) } catch where meansNoValue(error) { return [] }
    }
    func restingHeartRateIfAny(endingAt end: Date, lookbackDays: Int) async throws -> Double? {
        do { return try await restingHeartRateAverage(endingAt: end, lookbackDays: lookbackDays) } catch where meansNoValue(error) { return nil }
    }
    private func meansNoValue(_ error: Error) -> Bool {
        let code = (error as? HKError)?.code
        return code == .errorNoData || code == .errorAuthorizationNotDetermined
    }
}

/// One heart-rate reading, and which app or device wrote it.
struct HeartReading: Equatable {
    let date: Date
    let bpm: Double
    let source: String
}

/// Heart rate as sources write it: some every few seconds, some every minute or two.
enum HeartReadings {
    /// Fewer real readings than this after a workout are not drawn as a recovery graph.
    static let enoughForRecovery = 6

    /// In time order, with a minute that two sources reported counted once: the readings of the source with the most in that
    /// minute, each taken as the mean of the sources. A minute with one source is left as it is.
    static func merged(_ readings: [HeartReading]) -> [HeartReading] {
        let minutes = Dictionary(grouping: readings) { Int(($0.date.timeIntervalSinceReferenceDate / 60).rounded(.down)) }
        return minutes.keys.sorted().flatMap { minute -> [HeartReading] in
            let sources = Dictionary(grouping: minutes[minute, default: []].sorted { $0.date < $1.date }, by: \.source).values
                .sorted { a, b in
                    a.count != b.count ? a.count > b.count : (a[0].date, a[0].source) < (b[0].date, b[0].source)
                }
            guard let densest = sources.first, sources.count > 1 else { return sources.first ?? [] }
            let others = sources.dropFirst().map { $0.reduce(0) { $0 + $1.bpm } / Double($0.count) }
            return densest.map {
                HeartReading(date: $0.date, bpm: ($0.bpm + others.reduce(0, +)) / Double(sources.count), source: $0.source)
            }
        }
    }

    /// The median time between one reading and the next; nil with fewer than two moments.
    static func typicalGap(_ readings: [HeartReading]) -> TimeInterval? {
        let gaps = zip(readings, readings.dropFirst()).map { $1.date.timeIntervalSince($0.date) }.filter { $0 > 0 }.sorted()
        guard !gaps.isEmpty else { return nil }
        let middle = gaps.count / 2
        return gaps.count % 2 == 1 ? gaps[middle] : (gaps[middle - 1] + gaps[middle]) / 2
    }

    /// How many readings a stored series shows. For one stored before they were counted: its runs of equal values, since a
    /// sparse source's few readings were spread over many points.
    static func shown(in series: [Double], counted: Int?) -> Int {
        counted ?? series.indices.filter { $0 == 0 || series[$0] != series[$0 - 1] }.count
    }
}

/// What the recovery part of a linked session shows.
enum RecoveryDisplay: Equatable {
    case graph, notRecorded, nothing

    static func of(series: [Double], step: Double, counted: Int?, workoutEnd: Date?, now: Date, hasFigure: Bool = false) -> RecoveryDisplay {
        if HeartReadings.shown(in: series, counted: counted) >= HeartReadings.enoughForRecovery, step > 0 { return .graph }
        // With a figure its line says it all: a sparse source has no graph to draw.
        if hasFigure { return .nothing }
        // Not before the time for the later reading is over.
        if let workoutEnd, now < workoutEnd.addingTimeInterval(RecoveryFigure.latest) { return .nothing }
        return .notRecorded
    }

    @MainActor
    static func of(_ session: Session, now: Date = Date()) -> RecoveryDisplay {
        of(series: session.hkPostWorkoutHeartRateBPM, step: session.hkPostWorkoutHeartRateStepSeconds,
           counted: session.hkRecoverySampleCount, workoutEnd: session.hkWorkoutEnd, now: now,
           hasFigure: RecoveryFigure.stored(on: session) != nil)
    }
}

/// One figure for every source: heart rate at the end of a workout and heart rate at least two minutes after it.
struct RecoveryFigure: Equatable {
    let start: Double
    let later: Double
    /// Between the two readings.
    let seconds: Double

    /// The later reading is the first one this long after the workout ended, and no later than `latest`.
    static let earliest: TimeInterval = 120
    static let latest: TimeInterval = 420

    /// `during` and `after` are merged readings (a minute two sources reported counts once). The start value is the last reading
    /// inside the workout, when it is within one typical gap of the end. nil without both values.
    static func of(during: [HeartReading], after: [HeartReading], end: Date) -> RecoveryFigure? {
        guard let gap = HeartReadings.typicalGap(during),
              let first = during.last(where: { $0.date <= end }), end.timeIntervalSince(first.date) <= gap,
              let second = after.first(where: { $0.date.timeIntervalSince(end) >= earliest }),
              second.date.timeIntervalSince(end) <= latest
        else { return nil }
        return RecoveryFigure(start: first.bpm, later: second.bpm, seconds: second.date.timeIntervalSince(first.date))
    }

    /// The stored figure; nil unless all three are there.
    static func stored(on session: Session) -> RecoveryFigure? {
        guard let start = session.hkRecoveryStartBPM, let later = session.hkRecoveryLaterBPM,
              let seconds = session.hkRecoveryLaterSeconds else { return nil }
        return RecoveryFigure(start: start, later: later, seconds: seconds)
    }

    /// "Recovery: 115 → 107 bpm (−8), 2:20 after". The drop is left out when asked, or when the later value is not lower.
    func line(withDrop: Bool) -> String {
        let from = Int(start.rounded()), to = Int(later.rounded()), time = Int(seconds.rounded())
        let drop = withDrop && from > to ? " (−\(from - to))" : ""
        return "Recovery: \(from) → \(to) bpm\(drop), \(time / 60):\(String(format: "%02d", time % 60)) after"
    }

    func write(to session: Session) {
        session.hkRecoveryStartBPM = start
        session.hkRecoveryLaterBPM = later
        session.hkRecoveryLaterSeconds = seconds
    }
}

/// Resting energy for a workout: only the part of each sample that falls inside the workout counts. A sample reaching back to
/// midnight adds its share of the workout's minutes, not the whole day so far.
enum BasalEnergy {
    struct Sample: Equatable {
        /// Which app or device wrote it.
        let source: String
        let start: Date
        let end: Date
        let kilocalories: Double
    }

    /// Each sample is spread evenly over its own duration. Sources measure the same body, so at any moment only one counts (the
    /// larger rate): a watch and an app covering the same minutes are not added together.
    static func kilocalories(_ samples: [Sample], from: Date, to: Date) -> Double {
        // An instant sample stands for one second, so it has a rate.
        let spans = samples.map { (source: $0.source, start: $0.start, end: max($0.end, $0.start.addingTimeInterval(1)), kcal: $0.kilocalories) }
        let cuts = Set(spans.flatMap { [$0.start, $0.end] }.map { min(max($0, from), to) } + [from, to]).sorted()
        var total = 0.0
        for (a, b) in zip(cuts, cuts.dropFirst()) {
            var rate: [String: Double] = [:]
            for s in spans where s.start <= a && s.end >= b {
                rate[s.source, default: 0] += s.kcal / s.end.timeIntervalSince(s.start)
            }
            total += (rate.values.max() ?? 0) * b.timeIntervalSince(a)
        }
        return total
    }
}

/// Which Health workout may be attached to a session without being asked for: one that happened during it.
enum WorkoutMatch {
    struct Candidate: Equatable {
        let start: Date
        let end: Date
        /// 2 traditional strength training, 1 functional, 0 anything else.
        let strength: Int
    }

    /// For a session with no recorded start: how far from completion a workout may end.
    static let nearCompletion: TimeInterval = 15 * 60

    /// The time a workout has to touch. From the first logged set to completion; with no recorded start (or one that isn't before
    /// completion), the minutes either side of completion. nil with no completion: nothing to match against.
    static func window(startedAt: Date?, completedAt: Date?) -> (start: Date, end: Date, hasStart: Bool)? {
        guard let completedAt else { return nil }
        if let startedAt, startedAt < completedAt { return (startedAt, completedAt, true) }
        return (completedAt.addingTimeInterval(-nearCompletion), completedAt.addingTimeInterval(nearCompletion), false)
    }

    /// The candidate to attach: with a start, the workout must overlap the session; without one, it must contain completion or end
    /// within `nearCompletion` of it. Several: the longest overlap, then strength training, then the earlier. None: nil.
    static func best(_ candidates: [Candidate], startedAt: Date?, completedAt: Date?) -> Int? {
        guard let completedAt, let w = window(startedAt: startedAt, completedAt: completedAt) else { return nil }
        func overlap(_ c: Candidate) -> Int { Int(min(c.end, w.end).timeIntervalSince(max(c.start, w.start)).rounded()) }
        let qualifying = candidates.indices.filter { i in
            let c = candidates[i]
            if w.hasStart { return overlap(c) > 0 }
            return (c.start <= completedAt && c.end >= completedAt) || abs(c.end.timeIntervalSince(completedAt)) <= nearCompletion
        }
        return qualifying.max { a, b in
            let x = candidates[a], y = candidates[b]
            return (overlap(x), x.strength, y.start) < (overlap(y), y.strength, x.start)
        }
    }
}

/// Health can hold one workout twice, with the same start and end (an app that rewrites it after its activity type is edited).
/// The two are one workout: listed once, and held by one session.
enum SameWorkout {
    static func times(_ start: Date?, _ end: Date?, _ otherStart: Date?, _ otherEnd: Date?) -> Bool {
        guard let start, let end, let otherStart, let otherEnd else { return false }
        func second(_ d: Date) -> Int { Int(d.timeIntervalSinceReferenceDate.rounded()) }
        return second(start) == second(otherStart) && second(end) == second(otherEnd)
    }

    /// Each workout once: of those with one start and end, strength training before anything else, then the later end (they
    /// can differ within the second), then the first in UUID order. The order Health gives them in does not matter.
    static func listedOnce(_ workouts: [HKWorkout]) -> [HKWorkout] {
        var kept: [HKWorkout] = []
        for w in workouts {
            guard let i = kept.firstIndex(where: { times($0.startDate, $0.endDate, w.startDate, w.endDate) }) else {
                kept.append(w)
                continue
            }
            if preferred(w, to: kept[i]) { kept[i] = w }
        }
        return kept
    }

    private static func preferred(_ a: HKWorkout, to b: HKWorkout) -> Bool {
        let x = strength(a.workoutActivityType), y = strength(b.workoutActivityType)
        if x != y { return x > y }
        if a.endDate != b.endDate { return a.endDate > b.endDate }
        return a.uuid.uuidString < b.uuid.uuidString
    }

    /// 2 traditional strength training, 1 functional, 0 anything else.
    static func strength(_ type: HKWorkoutActivityType) -> Int {
        switch type {
        case .traditionalStrengthTraining: return 2
        case .functionalStrengthTraining: return 1
        default: return 0
        }
    }
}

enum HealthKitWorkoutSummarySyncService {

    private static let store = HKHealthStore()

    // MARK: - HR Zone Model (v2)

    /// Apple-like zoning works best with HR Reserve (HRR / Karvonen).
    /// We still need an HRmax estimate; "Fox" (220-age) tends to mirror Apple thresholds more closely for many users.
    private enum HRMaxFormula {
        case fox       // 220 - age
        case tanaka    // 208 - 0.7*age

        func estimate(ageYears: Int) -> Double {
            switch self {
            case .fox:
                return max(100, 220.0 - Double(ageYears))
            case .tanaka:
                return max(100, 208.0 - 0.7 * Double(ageYears))
            }
        }
    }

    private static let hrMaxFormula: HRMaxFormula = .fox

    // MARK: - Live data source

    /// The real HealthKit queries, behind `HealthKitDataSource`.
    struct LiveDataSource: HealthKitDataSource {
        func workoutCandidates(from start: Date, to end: Date) async throws -> [HKWorkout] {
            try await HealthKitWorkoutSummarySyncService.fetchWorkoutCandidates(from: start, to: end)
        }
        func workout(id: UUID) async throws -> HKWorkout? {
            try await HealthKitWorkoutSummarySyncService.fetchWorkout(id: id)
        }
        func basalSamples(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample] {
            try await HealthKitWorkoutSummarySyncService.fetchBasalSamples(from: start, to: end)
        }
        func heartRateStats(from start: Date, to end: Date) async throws -> (avg: Double, max: Double) {
            try await HealthKitWorkoutSummarySyncService.heartRateStats(from: start, to: end)
        }
        func heartRateSamples(from start: Date, to end: Date) async throws -> [HeartReading] {
            try await HealthKitWorkoutSummarySyncService.fetchHeartRateSamples(from: start, to: end)
        }
        func restingHeartRateAverage(endingAt end: Date, lookbackDays: Int) async throws -> Double? {
            try await HealthKitWorkoutSummarySyncService.restingHeartRateAverageBPM(endingAt: end, lookbackDays: lookbackDays)
        }
        func dateOfBirthComponents() throws -> DateComponents {
            try HealthKitWorkoutSummarySyncService.store.dateOfBirthComponents()
        }
    }

    // MARK: - Public API

    /// Attach the workout that happened during this session (`WorkoutMatch`) and pull its metrics; attach nothing otherwise.
    /// The query is non-strict, so a workout that only partly overlaps the window is still returned.
    @MainActor
    static func syncForCompletedSession(
        _ session: Session,
        in context: ModelContext,
        now: Date = Date(),
        figureAtAnyAge: Bool = false,
        source: HealthKitDataSource = LiveDataSource()
    ) async {
        do {
            // Never waits on authorization: a pending permission sheet must not stall the sync.
            // It reads what is already granted; new permissions are requested elsewhere, from a
            // foreground moment with nothing presented.
            print("ℹ️ HK sync: using existing grants (authorization is not requested here)")

            // A linked session keeps its link: a save, a second Complete or the launch auto-finish only fills in what is empty.
            if session.hkWorkoutUUID != nil {
                await refreshLinked(session, in: context, now: now, source: source)
                return
            }

            // Removed by hand: nothing is searched for.
            guard session.hkWorkoutSetByHand != true else {
                print("ℹ️ HK sync: the workout was removed by hand; nothing is attached.")
                return
            }

            guard let window = WorkoutMatch.window(startedAt: session.startedAt, completedAt: session.completedAt) else {
                print("ℹ️ HK sync: the session has no completion time; nothing is attached.")
                return
            }
            let found = try await source.workoutCandidates(from: window.start, to: window.end)
            print("🔎 HK candidates = \(found.count)")
            for wk in found {
                print("   • type=\(wk.workoutActivityType.rawValue) start=\(wk.startDate) end=\(wk.endDate) min=\(String(format: "%.1f", wk.duration / 60)) source=\(wk.sourceRevision.source.name)")
            }
            // One workout, one session: one that another session holds is not offered to this one.
            let others = linkedSessions(in: context, excluding: session)
            let list = SameWorkout.listedOnce(found).filter { w in !others.contains { holds($0, w) } }
            let candidates = list.map {
                WorkoutMatch.Candidate(start: $0.startDate, end: $0.endDate, strength: SameWorkout.strength($0.workoutActivityType))
            }
            guard let chosen = WorkoutMatch.best(candidates, startedAt: session.startedAt, completedAt: session.completedAt) else {
                print("ℹ️ No matching workout found.")
                return
            }
            let workout = list[chosen]

            print("✅ HK match: \(workout.workoutActivityType) start=\(workout.startDate) end=\(workout.endDate)")

            let reading = try await read(workout, in: context, source: source, keepingWhatFails: true)

            // The lifter may have chosen or removed a workout while Health was being read.
            guard session.hkWorkoutUUID == nil, session.hkWorkoutSetByHand != true else { return }
            write(reading, of: workout, to: session)
            // An older session gets its recovery figure only when the lifter asks: a choice by hand, or the link button.
            if figureAtAnyAge || isRecent(session, now: now) { reading.figure?.write(to: session) }

            try context.save()
            print("✅ HK workout summary synced to Session")
        } catch {
            print("⚠️ HK sync failed: \(error)")
        }
    }

    /// "Link Apple Health metrics": the lifter asked, so the recovery figure is read whatever the session's age.
    @MainActor
    static func linkFromHistory(_ session: Session, in context: ModelContext, now: Date = Date(),
                                source: HealthKitDataSource = LiveDataSource()) async {
        await syncForCompletedSession(session, in: context, now: now, figureAtAnyAge: true, source: source)
    }

    // MARK: - Reading a workout

    /// Everything stored from one workout. `graph`, `zones` and `recovery` are empty when Health has too few readings.
    private struct Reading {
        var active = 0.0, total = 0.0, avgHR = 0.0, maxHR = 0.0
        var graph: HeartRateSeries?
        var zones: (z1: Double, z2: Double, z3: Double, z4: Double, z5: Double)?
        var recovery: Recovery?
        var figure: RecoveryFigure?
    }

    /// Reads it all before anything is written. With `keepingWhatFails`, a failed heart-rate series read still gives the rest
    /// (the automatic link); otherwise it throws, and nothing is changed (a choice by hand).
    @MainActor
    private static func read(_ workout: HKWorkout, in context: ModelContext, source: HealthKitDataSource,
                             keepingWhatFails: Bool) async throws -> Reading {
        let start = workout.startDate, end = workout.endDate
        var reading = Reading()
        reading.active = workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0

        // v1: “Total Calories” approximation (active + basal in interval)
        reading.total = reading.active + BasalEnergy.kilocalories(try await source.basalIfAny(from: start, to: end), from: start, to: end)
        (reading.avgHR, reading.maxHR) = try await source.heartRateStatsIfAny(from: start, to: end)

        do {
            let samples = HeartReadings.merged(try await source.heartRateIfAny(from: start, to: end))
            let gap = HeartReadings.typicalGap(samples)
            if samples.count >= 2 {
                reading.graph = downsampleHRSeries(samples: samples, start: start, end: end, maxPoints: 140, typicalGap: gap)
                let birth = (try? context.fetch(FetchDescriptor<UserProfile>()))?.first?.birthDateOverride
                reading.zones = try await zoneDurations(samples, workoutStart: start, maxHR: reading.maxHR, profileBirthDate: birth, source: source)
            }
            // Read whether or not the workout itself has readings enough for a graph.
            reading.recovery = try await recoverySeries(after: end, typicalGap: gap, source: source)
            reading.figure = try await recoveryFigure(during: samples, end: end, source: source)
        } catch {
            guard keepingWhatFails else { throw error }
            print("⚠️ HK HR series/zones failed: \(error)")
        }
        return reading
    }

    /// The link and every value read with it, together: what the workout does not have is left empty.
    @MainActor
    private static func write(_ reading: Reading, of workout: HKWorkout, to session: Session) {
        session.hkWorkoutUUID = workout.uuid.uuidString
        session.hkWorkoutStart = workout.startDate
        session.hkWorkoutEnd = workout.endDate
        session.hkDuration = workout.duration
        session.hkActiveCalories = reading.active
        session.hkTotalCalories = reading.total
        session.hkAvgHeartRate = reading.avgHR
        session.hkMaxHeartRate = reading.maxHR
        session.hkHeartRateSeriesBPM = reading.graph?.series ?? []
        session.hkHeartRateSeriesStepSeconds = reading.graph?.step ?? 0
        session.hkGraphComplete = reading.graph?.complete
        session.hkZone1Seconds = reading.zones?.z1 ?? 0
        session.hkZone2Seconds = reading.zones?.z2 ?? 0
        session.hkZone3Seconds = reading.zones?.z3 ?? 0
        session.hkZone4Seconds = reading.zones?.z4 ?? 0
        session.hkZone5Seconds = reading.zones?.z5 ?? 0
        writeRecovery(reading.recovery, to: session)
    }

    private static func writeRecovery(_ recovery: Recovery?, to session: Session) {
        session.hkPostWorkoutHeartRateBPM = recovery?.series.series ?? []
        session.hkPostWorkoutHeartRateStepSeconds = recovery?.series.step ?? 0
        session.hkRecoveryComplete = recovery?.series.complete
        session.hkRecoverySampleCount = recovery?.readings
    }

    private static func clearWorkout(of session: Session) {
        session.hkWorkoutUUID = nil
        session.hkWorkoutStart = nil
        session.hkWorkoutEnd = nil
        session.hkDuration = 0
        session.hkActiveCalories = 0
        session.hkTotalCalories = 0
        session.hkAvgHeartRate = 0
        session.hkMaxHeartRate = 0
        session.hkHeartRateSeriesBPM = []
        session.hkHeartRateSeriesStepSeconds = 0
        session.hkGraphComplete = nil
        session.hkZone1Seconds = 0
        session.hkZone2Seconds = 0
        session.hkZone3Seconds = 0
        session.hkZone4Seconds = 0
        session.hkZone5Seconds = 0
        session.hkPostWorkoutHeartRateBPM = []
        session.hkPostWorkoutHeartRateStepSeconds = 0
        session.hkRecoveryComplete = nil
        session.hkRecoverySampleCount = nil
        session.hkRecoveryStartBPM = nil
        session.hkRecoveryLaterBPM = nil
        session.hkRecoveryLaterSeconds = nil
    }

    // MARK: - By hand

    /// A workout the lifter can pick for a session.
    struct WorkoutChoice: Identifiable {
        let workout: HKWorkout
        /// It happened during the session (the automatic match's window).
        let overlaps: Bool
        let isCurrent: Bool
        /// Another session holding it.
        let linkedElsewhere: Session?
        var id: UUID { workout.uuid }
    }

    /// The workouts that started on the session's day or the day either side: those that happened during it first (the longest
    /// overlap first), then the rest by start.
    @MainActor
    static func workoutChoices(for session: Session, in context: ModelContext, calendar: Calendar = .current,
                               source: HealthKitDataSource = LiveDataSource()) async throws -> [WorkoutChoice] {
        let day = calendar.startOfDay(for: session.startedAt ?? session.completedAt ?? session.date)
        guard let from = calendar.date(byAdding: .day, value: -1, to: day),
              let to = calendar.date(byAdding: .day, value: 2, to: day) else { return [] }
        let found = SameWorkout.listedOnce(try await source.workoutCandidates(from: from, to: to))
            .filter { $0.startDate >= from && $0.startDate < to }
        let window = WorkoutMatch.window(startedAt: session.startedAt, completedAt: session.completedAt)
        func overlap(_ w: HKWorkout) -> TimeInterval {
            guard let window else { return 0 }
            return max(0, min(w.endDate, window.end).timeIntervalSince(max(w.startDate, window.start)))
        }
        let others = linkedSessions(in: context, excluding: session)
        return found
            .sorted { a, b in
                let x = overlap(a), y = overlap(b)
                return x != y ? x > y : a.startDate < b.startDate
            }
            .map { w in
                WorkoutChoice(workout: w, overlaps: overlap(w) > 0, isCurrent: holds(session, w),
                              linkedElsewhere: others.first { holds($0, w) })
            }
    }

    enum LinkOutcome {
        case linked
        /// Another session holds it: nothing was changed. Ask, then link again with `moving`.
        case heldBy(Session)
    }

    /// The lifter's choice: links the workout and reads every value from it again. A session that holds it loses it, only with
    /// `moving`. When Health cannot be read, this throws and nothing is changed.
    @MainActor
    static func link(_ workout: HKWorkout, to session: Session, in context: ModelContext, moving: Bool = false,
                     source: HealthKitDataSource = LiveDataSource()) async throws -> LinkOutcome {
        func holders() -> [Session] { linkedSessions(in: context, excluding: session).filter { holds($0, workout) } }
        if !moving, let other = holders().first { return .heldBy(other) }
        let reading = try await read(workout, in: context, source: source, keepingWhatFails: false)
        for other in holders() {
            if !moving { return .heldBy(other) }
            clearWorkout(of: other)
            other.hkWorkoutSetByHand = true
        }
        // The same workout read again keeps its figure when Health now gives none; another workout's figure goes.
        let figure = reading.figure ?? (holds(session, workout) ? RecoveryFigure.stored(on: session) : nil)
        clearWorkout(of: session)
        write(reading, of: workout, to: session)
        figure?.write(to: session)
        session.hkWorkoutSetByHand = true
        try context.save()
        return .linked
    }

    /// The lifter's removal: the link and its values go, and the automatic search stays away.
    @MainActor
    static func removeWorkout(from session: Session, in context: ModelContext) throws {
        clearWorkout(of: session)
        session.hkWorkoutSetByHand = true
        try context.save()
    }

    /// The session's workout is this one, or its twin in Health.
    private static func holds(_ session: Session, _ workout: HKWorkout) -> Bool {
        guard let id = session.hkWorkoutUUID else { return false }
        return id == workout.uuid.uuidString
            || SameWorkout.times(session.hkWorkoutStart, session.hkWorkoutEnd, workout.startDate, workout.endDate)
    }

    @MainActor
    private static func linkedSessions(in context: ModelContext, excluding session: Session) -> [Session] {
        let linked = (try? context.fetch(FetchDescriptor<Session>(predicate: #Predicate { $0.hkWorkoutUUID != nil },
                                                                  sortBy: [SortDescriptor(\Session.date)]))) ?? []
        return linked.filter { $0.persistentModelID != session.persistentModelID }
    }

    // MARK: - Recovery

    static let recoveryLength: TimeInterval = 120

    /// A heart-rate series holds measured readings only. It is complete when the last real reading falls within one of the
    /// workout's typical gaps between readings of the window's end (never asking for closer than one point of the graph); until
    /// then it is read again (see `refreshLinked`). A sparse source can give nothing denser, so it is not asked for two days.
    typealias HeartRateSeries = (series: [Double], step: Double, complete: Bool)

    /// The recovery series and how many real readings it holds.
    private typealias Recovery = (series: HeartRateSeries, readings: Int)

    /// Heart rate over the two minutes after a workout ended, on the fixed step grid; nil with no reading. How many real readings
    /// it was made from decides whether it is drawn.
    private static func recoverySeries(after end: Date, typicalGap: TimeInterval?, source: HealthKitDataSource) async throws -> Recovery? {
        let until = end.addingTimeInterval(recoveryLength)
        let samples = HeartReadings.merged(try await source.heartRateIfAny(from: end, to: until))
        guard !samples.isEmpty else { return nil }
        return (downsampleHRSeries(samples: samples, start: end, end: until, maxPoints: 24, typicalGap: typicalGap), samples.count)
    }

    private static func recoveryFigure(during: [HeartReading], end: Date, source: HealthKitDataSource) async throws -> RecoveryFigure? {
        let after = HeartReadings.merged(try await source.heartRateIfAny(from: end, to: end.addingTimeInterval(RecoveryFigure.latest)))
        return RecoveryFigure.of(during: during, after: after, end: end)
    }

    private static func isRecent(_ session: Session, now: Date) -> Bool {
        session.completedAt.map { $0 >= now.addingTimeInterval(-recentAge) } ?? false
    }

    /// What Health did not have yet when an already linked session was synced, read from the linked workout. The link is never
    /// changed. For a session completed within `recentAge`, a graph or recovery series that is not complete is read again, and a
    /// complete one is final; a series stored before completeness was recorded counts as not complete. Empty zones, average, max
    /// and calories are filled in the same window, and so is a missing recovery figure. An empty recovery series is filled at any age.
    @MainActor
    static func refreshLinked(_ session: Session, in context: ModelContext, now: Date = Date(),
                              source: HealthKitDataSource = LiveDataSource()) async {
        guard let id = session.hkWorkoutUUID.flatMap(UUID.init(uuidString:)) else { return }
        let recent = isRecent(session, now: now)
        // Once stored the figure is final.
        let needsFigure = recent && RecoveryFigure.stored(on: session) == nil
        let graphIncomplete = recent && session.hkGraphComplete != true
        let needsSeries = graphIncomplete
            || (recent && (hasNoZones(session) || session.hkAvgHeartRate == 0 || session.hkMaxHeartRate == 0))
        let needsRecovery = session.hkPostWorkoutHeartRateBPM.isEmpty || (recent && session.hkRecoveryComplete != true)
        guard needsSeries || needsRecovery || needsFigure else { return }
        do {
            guard let workout = try await source.workout(id: id) else { return }
            var changed = false
            if needsSeries {
                changed = try await fillSeries(session, from: workout, replacing: graphIncomplete, in: context, source: source)
            }
            // The lifter may have changed or removed the workout while it was being read.
            guard session.hkWorkoutUUID == id.uuidString else { return }
            // An empty series waits for the two minutes to be over; a partial one is read whenever asked.
            if needsRecovery,
               !session.hkPostWorkoutHeartRateBPM.isEmpty || now >= workout.endDate.addingTimeInterval(recoveryLength) {
                let during = HeartReadings.merged(try await source.heartRateIfAny(from: workout.startDate, to: workout.endDate))
                if let post = try await recoverySeries(after: workout.endDate, typicalGap: HeartReadings.typicalGap(during), source: source),
                   session.hkWorkoutUUID == id.uuidString,
                   // A re-read never shortens what is stored.
                   keepsAll(post, of: session) {
                    writeRecovery(post, to: session)
                    changed = true
                }
            }
            if needsFigure, now >= workout.endDate.addingTimeInterval(RecoveryFigure.earliest) {
                let during = HeartReadings.merged(try await source.heartRateIfAny(from: workout.startDate, to: workout.endDate))
                if let figure = try await recoveryFigure(during: during, end: workout.endDate, source: source),
                   session.hkWorkoutUUID == id.uuidString, RecoveryFigure.stored(on: session) == nil {
                    figure.write(to: session)
                    changed = true
                }
            }
            guard changed else { return }
            try context.save()
            print("✅ HK linked session filled in")
        } catch {
            print("⚠️ HK refresh failed: \(error)")
        }
    }

    /// How many points of a stored series are certainly measured. One stored before completeness was recorded may end in repeats of
    /// its last reading, which cannot be told from real ones, so its final run of equal values is not counted.
    private static func measuredCount(_ series: [Double], recorded: Bool) -> Int {
        guard !recorded, let last = series.last else { return series.count }
        return series.count - series.reversed().prefix { $0 == last }.count
    }

    /// Whether a new recovery reading holds no less than the stored one: as many points, and as many real readings where
    /// they were counted.
    private static func keepsAll(_ new: Recovery, of session: Session) -> Bool {
        new.series.series.count >= measuredCount(session.hkPostWorkoutHeartRateBPM, recorded: session.hkRecoveryComplete != nil)
            && new.readings >= (session.hkRecoverySampleCount ?? 0)
    }

    private static func hasNoZones(_ s: Session) -> Bool {
        [s.hkZone1Seconds, s.hkZone2Seconds, s.hkZone3Seconds, s.hkZone4Seconds, s.hkZone5Seconds].allSatisfy { $0 == 0 }
    }

    /// The graph, zones, average, max and calories of a linked session: the empty ones, or with `replacing` (the graph was not
    /// complete) all that Health can now give. Nothing is replaced by an empty value, and when the new graph has fewer readings
    /// than the stored one, the stored graph and the values read with it stay. Every read happens before the first write.
    /// Returns whether anything was written.
    @MainActor
    private static func fillSeries(_ session: Session, from workout: HKWorkout, replacing: Bool, in context: ModelContext,
                                   source: HealthKitDataSource) async throws -> Bool {
        let start = workout.startDate, end = workout.endDate
        let active = workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0
        var total = 0.0
        if replacing || session.hkTotalCalories == 0 {
            let basal = try await source.basalIfAny(from: start, to: end)
            // With no resting energy to add, active calories alone never replace a stored total.
            if !basal.isEmpty || session.hkTotalCalories == 0 {
                total = active + BasalEnergy.kilocalories(basal, from: start, to: end)
            }
        }
        var stats: (avg: Double, max: Double) = (0, 0)
        if replacing || session.hkAvgHeartRate == 0 || session.hkMaxHeartRate == 0 {
            stats = try await source.heartRateStatsIfAny(from: start, to: end)
        }
        let samples = HeartReadings.merged(try await source.heartRateIfAny(from: start, to: end))
        var series: HeartRateSeries?
        var zones: (z1: Double, z2: Double, z3: Double, z4: Double, z5: Double)?
        if samples.count >= 2 {
            series = downsampleHRSeries(samples: samples, start: start, end: end, maxPoints: 140,
                                        typicalGap: HeartReadings.typicalGap(samples))
            if replacing || hasNoZones(session) {
                let maxHR = stats.max > 0 ? stats.max : session.hkMaxHeartRate
                let birth = (try? context.fetch(FetchDescriptor<UserProfile>()))?.first?.birthDateOverride
                zones = try await zoneDurations(samples, workoutStart: start, maxHR: maxHR, profileBirthDate: birth, source: source)
            }
        }

        // The link may have changed during the reads above: nothing from this workout is written then.
        guard session.hkWorkoutUUID == workout.uuid.uuidString else { return false }

        // A re-read never shortens: a poorer one only fills what is empty.
        let replacing = replacing && series.map {
            $0.series.count >= measuredCount(session.hkHeartRateSeriesBPM, recorded: session.hkGraphComplete != nil)
        } ?? false

        var changed = false
        func write(_ field: ReferenceWritableKeyPath<Session, Double>, _ value: Double) {
            guard value > 0, replacing || session[keyPath: field] == 0 else { return }
            session[keyPath: field] = value
            changed = true
        }
        write(\.hkActiveCalories, active)
        write(\.hkTotalCalories, total)
        write(\.hkAvgHeartRate, stats.avg)
        write(\.hkMaxHeartRate, stats.max)
        if let series, replacing || session.hkHeartRateSeriesBPM.isEmpty {
            session.hkHeartRateSeriesBPM = series.series
            session.hkHeartRateSeriesStepSeconds = series.step
            session.hkGraphComplete = series.complete
            changed = true
        }
        if let zones, replacing || hasNoZones(session), [zones.z1, zones.z2, zones.z3, zones.z4, zones.z5].contains(where: { $0 > 0 }) {
            session.hkZone1Seconds = zones.z1
            session.hkZone2Seconds = zones.z2
            session.hkZone3Seconds = zones.z3
            session.hkZone4Seconds = zones.z4
            session.hkZone5Seconds = zones.z5
            changed = true
        }
        return changed
    }

    // MARK: - Recent sessions

    /// How long after completion Health is still looked at again.
    static let recentAge: TimeInterval = 48 * 3600

    /// Completed sessions whose completion is within `recentAge`, newest first.
    @MainActor
    static func recentlyCompleted(in context: ModelContext, now: Date) -> [Session] {
        let all = (try? context.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .reverse)]))) ?? []
        return all.filter { s in
            guard s.status == .completed, let done = s.completedAt else { return false }
            return done >= now.addingTimeInterval(-recentAge)
        }
    }

    /// Run at app open: a recent session with nothing attached is searched for again, by the same rule as at completion.
    @MainActor
    static func retryRecentUnlinked(in context: ModelContext, now: Date = Date(), source: HealthKitDataSource = LiveDataSource()) async {
        for session in recentlyCompleted(in: context, now: now) where session.hkWorkoutUUID == nil {
            await syncForCompletedSession(session, in: context, now: now, source: source)
        }
    }

    /// Run at app open and when History opens.
    @MainActor
    static func refreshRecentLinked(in context: ModelContext, now: Date = Date(), source: HealthKitDataSource = LiveDataSource()) async {
        for session in recentlyCompleted(in: context, now: now) {
            await refreshLinked(session, in: context, now: now, source: source)
        }
    }

    // MARK: - The re-read while the app is open

    /// How long after the window's end the app looks once more.
    static let rereadMargin: TimeInterval = 10

    /// When to read a session's heart rate again while the app is open: the window after its workout, plus the margin. nil when
    /// that moment has passed (opening the app reads it then), when both series are complete, or with no completion or linked
    /// workout, or a completion older than `recentAge`.
    static func rereadDate(completedAt: Date?, workoutEnd: Date?, graphComplete: Bool?, recoveryComplete: Bool?, now: Date) -> Date? {
        guard let completedAt, let workoutEnd, completedAt >= now.addingTimeInterval(-recentAge),
              graphComplete != true || recoveryComplete != true else { return nil }
        let due = workoutEnd.addingTimeInterval(recoveryLength + rereadMargin)
        return due > now ? due : nil
    }

    @MainActor private static var rereads: [PersistentIdentifier: Task<Void, Never>] = [:]

    /// One pending re-read per session: asking again replaces it.
    @MainActor
    static func scheduleReread(of session: Session, in context: ModelContext) {
        let id = session.persistentModelID, now = Date()
        rereads.removeValue(forKey: id)?.cancel()
        guard let due = rereadDate(completedAt: session.completedAt, workoutEnd: session.hkWorkoutEnd,
                                   graphComplete: session.hkGraphComplete, recoveryComplete: session.hkRecoveryComplete, now: now) else { return }
        rereads[id] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(due.timeIntervalSince(now) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            rereads[id] = nil
            // Fetched again: the session may have been deleted or restored over while waiting.
            guard let current = recentlyCompleted(in: context, now: Date()).first(where: { $0.persistentModelID == id }) else { return }
            await refreshLinked(current, in: context)
        }
    }

    /// Run when the app comes to the foreground.
    @MainActor
    static func scheduleRereads(in context: ModelContext) {
        for session in recentlyCompleted(in: context, now: Date()) { scheduleReread(of: session, in: context) }
    }

    private static func fetchWorkout(id: UUID) async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: HKQuery.predicateForObject(with: id),
                                      limit: 1, sortDescriptors: nil) { _, samples, error in
                if let error { return continuation.resume(throwing: error) }
                continuation.resume(returning: (samples as? [HKWorkout])?.first)
            }
            store.execute(query)
        }
    }

    // MARK: - Candidate Selection

    private static func fetchWorkoutCandidates(from start: Date, to end: Date) async throws -> [HKWorkout] {
        // Non-strict options so overlapping workouts still show up.
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])

        return try await withCheckedThrowingContinuation { continuation in
            let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)

            let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: predicate, limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [sort]) { _, samples, error in
                if let error { return continuation.resume(throwing: error) }
                continuation.resume(returning: (samples as? [HKWorkout]) ?? [])
            }

            store.execute(query)
        }
    }

    // MARK: - Heart Rate Stats / Calories

    private static func heartRateStats(from start: Date, to end: Date) async throws -> (avg: Double, max: Double) {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return (0, 0) }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(
                quantityType: hrType,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage, .discreteMax],
                anchorDate: start,
                intervalComponents: DateComponents(second: 30)
            )

            query.initialResultsHandler = { _, results, error in
                if let error { return continuation.resume(throwing: error) }

                var sum: Double = 0
                var count: Double = 0
                var maxVal: Double = 0

                results?.enumerateStatistics(from: start, to: end) { stats, _ in
                    if let avgQ = stats.averageQuantity() {
                        let v = avgQ.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                        sum += v
                        count += 1
                    }
                    if let maxQ = stats.maximumQuantity() {
                        let v = maxQ.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                        if v > maxVal { maxVal = v }
                    }
                }

                let avg = (count > 0) ? (sum / count) : 0
                continuation.resume(returning: (avg, maxVal))
            }

            store.execute(query)
        }
    }

    private static func fetchBasalSamples(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample] {
        guard let type = HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned) else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                if let error { return continuation.resume(throwing: error) }
                let found = (samples as? [HKQuantitySample]) ?? []
                continuation.resume(returning: found.map {
                    BasalEnergy.Sample(source: $0.sourceRevision.source.bundleIdentifier, start: $0.startDate, end: $0.endDate,
                                       kilocalories: $0.quantity.doubleValue(for: .kilocalorie()))
                })
            }
            store.execute(query)
        }
    }

    // MARK: - HR series + zones + post-workout HR

    /// ✅ v2 Zones: HRR (Karvonen) using 30-day resting HR average and an age from HealthKit (or the Settings birthdate).
    /// With no age there is no HRR model: the legacy %-of-max zones are used instead, never an assumed age.
    private static func zoneDurations(_ samples: [HeartReading], workoutStart: Date, maxHR: Double, profileBirthDate: Date?,
                                      source: HealthKitDataSource) async throws -> (z1: Double, z2: Double, z3: Double, z4: Double, z5: Double) {
        let rhr30 = try await source.restingHeartRateIfAny(endingAt: workoutStart, lookbackDays: 30)
        let ageYears = HeartRateAge.ageYears(
            healthKitBirth: try? source.dateOfBirthComponents(),
            profileOverride: profileBirthDate,
            at: workoutStart
        )
        if case .hrr(let age, let restingHR) = HeartRateAge.zoneModel(ageYears: ageYears, restingHR: rhr30) {
            return computeZoneDurationsHRR(samples: samples, hrMax: hrMaxFormula.estimate(ageYears: age), restingHR: restingHR)
        }
        return computeZoneDurationsPercentMax(samples: samples, maxHR: maxHR > 0 ? maxHR : 180)
    }

    private static func fetchHeartRateSamples(from start: Date, to end: Date) async throws -> [HeartReading] {
        guard let hrType = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return [] }

        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: hrType,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [sort]
            ) { _, samples, error in
                if let error { return continuation.resume(throwing: error) }
                continuation.resume(returning: ((samples as? [HKQuantitySample]) ?? []).map {
                    HeartReading(date: $0.startDate, bpm: $0.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())),
                                 source: $0.sourceRevision.source.bundleIdentifier)
                })
            }

            store.execute(query)
        }
    }

    /// 30-day average Resting Heart Rate (bpm) from Apple Health.
    private static func restingHeartRateAverageBPM(endingAt end: Date, lookbackDays: Int) async throws -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .restingHeartRate) else { return nil }
        let start = Calendar.current.date(byAdding: .day, value: -lookbackDays, to: end)
            ?? end.addingTimeInterval(-Double(lookbackDays) * 86400)

        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: [.discreteAverage]
            ) { _, result, error in
                if let error { return continuation.resume(throwing: error) }
                let avg = result?.averageQuantity()?.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
                continuation.resume(returning: avg)
            }

            store.execute(query)
        }
    }

    /// Downsample heart rate to <= maxPoints evenly spaced points, none past the last reading: it is never repeated out to the end
    /// of the window.
    private static func downsampleHRSeries(
        samples: [HeartReading],
        start: Date,
        end: Date,
        maxPoints: Int,
        typicalGap: TimeInterval?
    ) -> HeartRateSeries {
        guard let lastReading = samples.last?.date else { return ([], 0, false) }

        let total = max(1, end.timeIntervalSince(start))
        let rawStep = total / Double(maxPoints)
        let step = max(5.0, (rawStep / 5.0).rounded() * 5.0) // round to 5s

        var series: [Double] = []
        series.reserveCapacity(min(maxPoints, 200))

        var targetTime = start
        var i = 0

        while targetTime <= min(end, lastReading) {
            while i < samples.count && samples[i].date < targetTime {
                i += 1
            }

            let sampleIndex: Int
            if i == 0 {
                sampleIndex = 0
            } else if i >= samples.count {
                sampleIndex = samples.count - 1
            } else {
                let prev = samples[i - 1].date
                let next = samples[i].date
                sampleIndex = (targetTime.timeIntervalSince(prev) <= next.timeIntervalSince(targetTime)) ? (i - 1) : i
            }

            let bpm = samples[sampleIndex].bpm
            series.append(bpm)

            targetTime = targetTime.addingTimeInterval(step)
            if series.count >= maxPoints { break }
        }

        return (series, step, lastReading >= end.addingTimeInterval(-max(step, typicalGap ?? 0)))
    }

    // MARK: - Zone calculation

    /// v2: Zones based on HRR (Karvonen).
    /// Z1 <60%, Z2 60–70%, Z3 70–80%, Z4 80–90%, Z5 >=90% of HRR, offset by Resting HR.
    private static func computeZoneDurationsHRR(
        samples: [HeartReading],
        hrMax: Double,
        restingHR: Double
    ) -> (z1: Double, z2: Double, z3: Double, z4: Double, z5: Double) {

        guard samples.count >= 2 else { return (0,0,0,0,0) }

        let rhr = max(30, restingHR)
        let maxHr = max(rhr + 40, hrMax)
        let hrr = max(1, maxHr - rhr)

        func boundary(_ pct: Double) -> Double { rhr + pct * hrr }

        let z1Upper = boundary(0.60)
        let z2Upper = boundary(0.70)
        let z3Upper = boundary(0.80)
        let z4Upper = boundary(0.90)

        var z1: Double = 0
        var z2: Double = 0
        var z3: Double = 0
        var z4: Double = 0
        var z5: Double = 0

        for idx in 0..<(samples.count - 1) {
            let a = samples[idx]
            let b = samples[idx + 1]

            let dt = max(0, b.date.timeIntervalSince(a.date))
            if dt == 0 { continue }

            let hr = a.bpm

            switch hr {
            case ..<z1Upper: z1 += dt
            case ..<z2Upper: z2 += dt
            case ..<z3Upper: z3 += dt
            case ..<z4Upper: z4 += dt
            default: z5 += dt
            }
        }

        return (z1, z2, z3, z4, z5)
    }

    /// Legacy v1 Zones based on % of max HR:
    /// Z1 <60%, Z2 60–70%, Z3 70–80%, Z4 80–90%, Z5 >=90%
    private static func computeZoneDurationsPercentMax(
        samples: [HeartReading],
        maxHR: Double
    ) -> (z1: Double, z2: Double, z3: Double, z4: Double, z5: Double) {

        guard samples.count >= 2 else { return (0,0,0,0,0) }

        let z1Upper = 0.60 * maxHR
        let z2Upper = 0.70 * maxHR
        let z3Upper = 0.80 * maxHR
        let z4Upper = 0.90 * maxHR

        var z1: Double = 0
        var z2: Double = 0
        var z3: Double = 0
        var z4: Double = 0
        var z5: Double = 0

        for idx in 0..<(samples.count - 1) {
            let a = samples[idx]
            let b = samples[idx + 1]

            let dt = max(0, b.date.timeIntervalSince(a.date))
            if dt == 0 { continue }

            let hr = a.bpm

            switch hr {
            case ..<z1Upper: z1 += dt
            case ..<z2Upper: z2 += dt
            case ..<z3Upper: z3 += dt
            case ..<z4Upper: z4 += dt
            default: z5 += dt
            }
        }

        return (z1, z2, z3, z4, z5)
    }
}


// MARK: - Age for heart-rate zones

/// Where the age behind the HRR zones comes from, and which zone model that allows.
/// Nothing is assumed: no age means no HRR zones.
enum HeartRateAge {

    enum ZoneModel: Equatable {
        case hrr(ageYears: Int, restingHR: Double)
        case percentMax
    }

    /// HealthKit's date of birth wins; otherwise the birthdate entered in Settings; otherwise nil.
    /// A birth date in the future, or an age outside 5...110, is treated as missing.
    static func ageYears(
        healthKitBirth: DateComponents?,
        profileOverride: Date?,
        at date: Date,
        calendar: Calendar = .current
    ) -> Int? {
        func age(from birth: Date) -> Int? {
            guard birth <= date,
                  let years = calendar.dateComponents([.year], from: birth, to: date).year,
                  (5...110).contains(years) else { return nil }
            return years
        }
        if let comps = healthKitBirth, comps.year != nil,
           let birth = calendar.date(from: comps), let years = age(from: birth) {
            return years
        }
        if let override = profileOverride { return age(from: override) }
        return nil
    }

    static func zoneModel(ageYears: Int?, restingHR: Double?) -> ZoneModel {
        guard let ageYears, let restingHR, restingHR > 0 else { return .percentMax }
        return .hrr(ageYears: ageYears, restingHR: restingHR)
    }
}
