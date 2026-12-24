import XCTest
import SwiftData
@testable import ElitePerformance

final class HistorySeedLoadTests: XCTestCase {

    private let now = Date()
    private func daysAgo(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: -n, to: now)! }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([
            Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
            UserProfile.self, User.self, CustomExercise.self
        ])
        return ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
    }

    private func session(
        _ ctx: ModelContext, status: SessionStatus, daysAgo n: Int, exerciseId: String = "bench_press",
        reps: [Int] = [], loads: [Double] = [], suggested: Double = 0,
        rirs: [Int] = [], wave: String? = nil, restPause: [String] = [], drop: [String] = [], rpFlags: [Bool] = [],
        maintenance: Bool = false
    ) -> Session {
        let item = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: suggested)
        item.plannedLoadsBySet = [suggested, suggested, suggested]
        item.actualReps = reps
        item.actualLoads = loads
        item.actualRIRs = rirs
        item.waveRaw = wave
        item.restPausePatternsBySet = restPause
        item.dropSetPatternsBySet = drop
        item.usedRestPauseFlags = rpFlags
        let s = Session(date: daysAgo(n), status: status, weekIndex: 1, items: [item])
        if maintenance {
            let m = MesoBlock(name: "Maintenance Block", startDate: daysAgo(30), status: .active, totalWeeks: 4, isMaintenance: true)
            ctx.insert(m)
            s.meso = m
        }
        ctx.insert(s)
        return s
    }

    private func seed(_ sessions: [Session], id: String = "bench_press", reps: Int = 8, rir: Int = 2,
                      increment: Double = 2.5, credit: Bool = false) -> Double? {
        HistorySeedLoad.load(for: id, goalReps: reps, targetRIR: rir, in: sessions,
                             loadIncrement: increment, referenceDate: now, creditRIR: credit)
    }

    func test_completedHistory_seedsFromInverseEpley() throws {
        let ctx = try makeContext()
        // 100 x 10 -> e1RM 133.33; at 8 reps / 2 RIR: 133.33 / 1.2667 * 0.95 = 100.0
        let s = session(ctx, status: .completed, daysAgo: 0, reps: [10, 8, 8], loads: [100, 100, 100])
        XCTAssertEqual(seed([s]), 100.0)
    }

    func test_roundsDownToTheUsersIncrement_exceptANearMiss() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [104])   // raw 104.0
        XCTAssertEqual(seed([s], increment: 5), 100.0, "1 short of 105 is exactly a fifth of the step: floor")
        XCTAssertEqual(seed([s], increment: 2.5), 102.5, "1.0 short of 105 is more than 0.5: floor")
        let near = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [104.2])   // raw 104.2
        XCTAssertEqual(seed([near], increment: 5), 105.0, "0.8 short of 105 is under a fifth of the step")
        XCTAssertEqual(seed([near], increment: 2.5), 102.5, "0.8 short of 105 at 2.5 is not under 0.5: floor")
        let exact = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100])   // float noise: 99.99999999
        XCTAssertEqual(seed([exact], increment: 2.5), 100.0, "a whole increment is kept")
    }

    func test_RIR2History_forA4RepRIR3Target_roundsDownFromTheExactLoad() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [2])
        // e1RM 130 x (9+2) = 177.67; / (1 + 4/30) = 156.76; x 0.925 = 145.007 exact.
        XCTAssertEqual(seed([s], reps: 4, rir: 3, increment: 2.5, credit: true), 145.0)
        // At a 5 lb step the same exact load floors to 145, and a 10 lb step to 140 — never 150.
        XCTAssertEqual(seed([s], reps: 4, rir: 3, increment: 5, credit: true), 145.0)
        XCTAssertEqual(seed([s], reps: 4, rir: 3, increment: 10, credit: true), 140.0)
    }

    func test_decay_anOldHeavySetCountsLessThanARecentLighterOne() throws {
        let ctx = try makeContext()
        let oldHeavy = session(ctx, status: .completed, daysAgo: 84, reps: [10], loads: [120])   // 4 half-lives
        let recentLight = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100])
        let blended = try XCTUnwrap(seed([oldHeavy, recentLight]))
        let recentOnly = try XCTUnwrap(seed([recentLight]))
        XCTAssertGreaterThanOrEqual(blended, recentOnly)
        XCTAssertLessThan(blended, 105, "the 84-day-old 120 carries 1/16 of the weight: it nudges, not leads")
        let equalAge = try XCTUnwrap(seed([session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [120]), recentLight]))
        XCTAssertGreaterThan(equalAge, blended, "the same heavy set, but recent, pulls much harder")
    }

    func test_ignoresPlannedAndInProgressSessions_evenWithActuals() throws {
        let ctx = try makeContext()
        let planned = session(ctx, status: .planned, daysAgo: -3, reps: [10], loads: [300])
        let live = session(ctx, status: .inProgress, daysAgo: 0, reps: [10], loads: [300])
        XCTAssertNil(seed([planned, live]))
        let done = session(ctx, status: .completed, daysAgo: 7, reps: [10], loads: [100])
        XCTAssertEqual(seed([planned, live, done]), 100.0, "only the completed session counts")
    }

    func test_ignoresSuggestedAndPlannedLoads() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 1, suggested: 200)   // nothing actually logged
        XCTAssertNil(seed([s]))
    }

    func test_ignoresSetsWithoutRepsOrLoad() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 1, reps: [0, 10, 5], loads: [500, 0, 0])
        XCTAssertNil(seed([s]))
    }

    func test_canonicalAliasMatch() throws {
        let ctx = try makeContext()
        // Legacy UUID spelling of arnold_press in history; the catalog id on the request.
        let s = session(ctx, status: .completed, daysAgo: 0, exerciseId: "31c44a80-6c56-4e9d-aca1-ee754cd157b6",
                        reps: [10], loads: [100])
        XCTAssertEqual(seed([s], id: "arnold_press"), 100.0)
        let s2 = session(ctx, status: .completed, daysAgo: 0, exerciseId: "arnold_press", reps: [10], loads: [100])
        XCTAssertEqual(seed([s2], id: "31c44a80-6c56-4e9d-aca1-ee754cd157b6"), 100.0)
    }

    func test_doesNotMatchADifferentExercise() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 0, exerciseId: "bench_press", reps: [10], loads: [100])
        XCTAssertNil(seed([s], id: "arnold_press"))
    }

    func test_bodyweightReturnsZero_evenWithHistory() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 0, exerciseId: "pull_up", reps: [8], loads: [25])
        XCTAssertEqual(seed([s], id: "pull_up"), 0)
        XCTAssertEqual(seed([], id: "pull_up"), 0, "bodyweight is 0, not nil, with or without history")
    }

    func test_noHistory_isNil() throws {
        XCTAssertNil(seed([]))
    }

    func test_decayWeighting_favorsRecentSessions() throws {
        let ctx = try makeContext()
        let old = session(ctx, status: .completed, daysAgo: 42, reps: [10], loads: [80])
        let recent = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100])
        let both = try XCTUnwrap(seed([old, recent]))
        XCTAssertGreaterThan(both, 80)
        XCTAssertLessThan(both, 100)
        XCTAssertGreaterThan(both, 90, "a 6-week-old session carries a quarter of the recent one's weight")
    }

    // MARK: - C3b: logged RIR and non-representative sets

    // EEE: seeding is reps-only by default. Old RIRs are plan-prefilled (84% equal the plan) and must not inflate loads.
    func test_defaultSeeds_ignoreRIR_entirely() throws {
        let ctx = try makeContext()
        let rirs: [[Int]] = [[0], [2], [4], [9], [-1]]
        let seeds = try rirs.map { try XCTUnwrap(seed([session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: $0)])) }
        XCTAssertEqual(Set(seeds).count, 1, "130 x 9 seeds the same load whatever RIR was logged: \(seeds)")
        let none = try XCTUnwrap(seed([session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130])]))
        XCTAssertEqual(seeds[0], none)
        let peaks = try rirs.map { try XCTUnwrap(peak([session(ctx, status: .completed, daysAgo: 1, reps: [9], loads: [130], rirs: $0)])) }
        XCTAssertEqual(Set(peaks).count, 1, "the peak seed ignores RIR too: \(peaks)")
        // And the credited number really is higher, so the default is a real change.
        let credited = try XCTUnwrap(seed([session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [2])], credit: true))
        XCTAssertGreaterThan(credited, seeds[0])
    }

    func test_missedSourceSeeding_andNextMesoPlan_useRepsOnlyE1RM() throws {
        // 100 x 10 @ RIR 4 and @ RIR 0 must produce identical next-meso seeds.
        let ctx = try makeContext()
        let a = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [100], rirs: [4])
        let b = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [100], rirs: [0])
        for (x, y) in [(a, b)] {
            let sa = HistorySeedLoad.nextMesoSeed(for: "bench_press", goalReps: 8, targetRIR: 2, previousMeso: [x], allSessions: [x], loadIncrement: 2.5, isFixedLoad: false, referenceDate: now)
            let sb = HistorySeedLoad.nextMesoSeed(for: "bench_press", goalReps: 8, targetRIR: 2, previousMeso: [y], allSessions: [y], loadIncrement: 2.5, isFixedLoad: false, referenceDate: now)
            XCTAssertEqual(sa.load, sb.load)
        }
    }

    func test_loggedRIR_raisesTheSeed() throws {
        let ctx = try makeContext()
        let rir0 = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [0])
        let rir2 = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [2])
        let heavy = try XCTUnwrap(seed([rir2], credit: true)), light = try XCTUnwrap(seed([rir0], credit: true))
        XCTAssertGreaterThan(heavy, light, "130x9@2 is a bigger lift than 130x9@0")
        // 130 x (9+2) -> e1RM 177.67; /1.2667 * 0.95 = 133.25 -> floor 132.5
        XCTAssertEqual(heavy, 132.5)
        XCTAssertEqual(light, 125.0)   // 130 x 9 -> e1RM 169 -> 126.75, 0.75 short of 127.5 (more than half a step window of 0.5) -> floor 125
    }

    func test_missingRIR_countsAsZero_andRIRIsClampedToFour() throws {
        let ctx = try makeContext()
        let none = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130])
        let zero = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [0])
        XCTAssertEqual(seed([none], credit: true), seed([zero], credit: true))
        let four = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [4])
        let seven = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [7])
        XCTAssertEqual(seed([seven], credit: true), seed([four], credit: true), "RIR above 4 is not credited")
        let negative = session(ctx, status: .completed, daysAgo: 0, reps: [9], loads: [130], rirs: [-3])
        XCTAssertEqual(seed([negative], credit: true), seed([zero], credit: true), "negative RIR floors at 0")
        XCTAssertGreaterThan(try XCTUnwrap(seed([four], credit: true)), try XCTUnwrap(seed([zero], credit: true)))
    }

    func test_deloadItem_andMaintenanceBlock_areExcluded() throws {
        let ctx = try makeContext()
        let deload = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100], wave: "deload")
        XCTAssertNil(seed([deload]))
        // Maintenance sessions carry the deload wave on every item.
        let maint = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100], wave: "deload", maintenance: true)
        XCTAssertNil(seed([maint]))
        let a = session(ctx, status: .completed, daysAgo: 3, reps: [10], loads: [100], wave: "a")
        XCTAssertEqual(seed([deload, maint, a]), 100.0, "only the wave-A session counts")
    }

    func test_restPauseDropSkipAndWarmupSets_areExcluded() throws {
        let ctx = try makeContext()
        let base = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100])
        let baseline = try XCTUnwrap(seed([base]))

        // Each inflating set sits beside a normal 100 x 10 set; none may move the seed.
        let rpPattern = session(ctx, status: .completed, daysAgo: 0, reps: [10, 20], loads: [100, 100], restPause: ["", "5+3+2"])
        let rpFlag = session(ctx, status: .completed, daysAgo: 0, reps: [10, 20], loads: [100, 100], rpFlags: [false, true])
        let drop = session(ctx, status: .completed, daysAgo: 0, reps: [10, 20], loads: [100, 100], drop: ["", "80x8"])
        let skip = session(ctx, status: .completed, daysAgo: 0, reps: [10, 20], loads: [100, 100], restPause: ["", "SKIP"])
        let warmup = session(ctx, status: .completed, daysAgo: 0, reps: [10, 100], loads: [100, 45])   // 45 < 50% of 100
        for (name, s) in [("rest-pause pattern", rpPattern), ("rest-pause flag", rpFlag), ("drop", drop),
                          ("skip", skip), ("warm-up", warmup)] {
            XCTAssertEqual(seed([s]), baseline, name)
        }
        // A session of only excluded sets contributes nothing.
        let onlyRP = session(ctx, status: .completed, daysAgo: 0, reps: [10], loads: [100], restPause: ["5+3"])
        XCTAssertNil(seed([onlyRP]))
        // 50% exactly is kept (a real light set, not a warm-up).
        let half = session(ctx, status: .completed, daysAgo: 0, reps: [10, 100], loads: [100, 50])
        XCTAssertGreaterThan(try XCTUnwrap(seed([half])), baseline)
    }

    // MARK: - Peak seed (next meso)

    private func peak(_ sessions: [Session], id: String = "bench_press", reps: Int = 8, rir: Int = 2,
                      factor: Double = 0.95, increment: Double = 2.5, credit: Bool = false) -> Double? {
        HistorySeedLoad.peakLoad(for: id, goalReps: reps, targetRIR: rir, in: sessions,
                                 loadIncrement: increment, factor: factor, creditRIR: credit)
    }

    private func expectedPeak(load: Double, reps: Int, rir: Int, goalReps: Int = 8, goalRIR: Int = 2,
                              factor: Double = 0.95, increment: Double = 2.5, credit: Bool = false) -> Double {
        let e = E1RMCalculator.e1RM(load: load, reps: reps + (credit ? rir : 0))
        return HistorySeedLoad.roundedDown(E1RMCalculator.load(for: e, reps: goalReps, targetRIR: goalRIR) * factor, increment: increment)
    }

    func test_peak_picksTheBestSession_notTheMean() throws {
        let ctx = try makeContext()
        let heavy = session(ctx, status: .completed, daysAgo: 60, reps: [6, 6], loads: [140, 140], rirs: [1, 1], wave: "a")
        let light = session(ctx, status: .completed, daysAgo: 1, reps: [10, 10], loads: [100, 100], rirs: [2, 2], wave: "b")
        let p = try XCTUnwrap(peak([heavy, light], credit: true))
        XCTAssertEqual(p, expectedPeak(load: 140, reps: 6, rir: 1, credit: true))
        XCTAssertGreaterThan(p, try XCTUnwrap(seed([heavy, light], credit: true)), "recent light work does not pull a peak down")
    }

    func test_peak_creditsRIR_andClampsIt() throws {
        let ctx = try makeContext()
        let a = session(ctx, status: .completed, daysAgo: 1, reps: [8], loads: [100], rirs: [4])
        let b = session(ctx, status: .completed, daysAgo: 1, reps: [8], loads: [100], rirs: [9])
        XCTAssertEqual(peak([a], credit: true), peak([b], credit: true), "RIR above 4 is not credited")
        XCTAssertEqual(peak([a], credit: true), expectedPeak(load: 100, reps: 8, rir: 4, credit: true))
    }

    func test_peak_excludesDeloadInsertedMaintenanceAndPlanned() throws {
        let ctx = try makeContext()
        let deload = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [200], wave: "deload")
        let inserted = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [200], wave: "a")
        inserted.insertedDeload = true
        let maint = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [200], wave: "a", maintenance: true)
        let planned = session(ctx, status: .planned, daysAgo: 1, reps: [10], loads: [200], wave: "a")
        XCTAssertNil(peak([deload, inserted, maint, planned], credit: true))
        let real = session(ctx, status: .completed, daysAgo: 5, reps: [8], loads: [100], rirs: [2], wave: "a")
        XCTAssertEqual(peak([deload, inserted, maint, planned, real], credit: true), expectedPeak(load: 100, reps: 8, rir: 2, credit: true))
    }

    func test_peak_excludesRestPauseDropSkipAndWarmupSets() throws {
        let ctx = try makeContext()
        let base = session(ctx, status: .completed, daysAgo: 1, reps: [10], loads: [100])
        let baseline = try XCTUnwrap(peak([base]))
        let rp = session(ctx, status: .completed, daysAgo: 1, reps: [10, 20], loads: [100, 100], restPause: ["", "5+3+2"])
        let drop = session(ctx, status: .completed, daysAgo: 1, reps: [10, 20], loads: [100, 100], drop: ["", "80x8"])
        let skip = session(ctx, status: .completed, daysAgo: 1, reps: [10, 20], loads: [100, 100], restPause: ["", "SKIP"])
        let warmup = session(ctx, status: .completed, daysAgo: 1, reps: [10, 100], loads: [100, 45])
        for s in [rp, drop, skip, warmup] { XCTAssertEqual(peak([s]), baseline) }
    }

    func test_peak_factorIsApplied_andRoundsDown() throws {
        let ctx = try makeContext()
        let s = session(ctx, status: .completed, daysAgo: 1, reps: [8, 8], loads: [137, 137], rirs: [2, 2])
        let full = try XCTUnwrap(peak([s], factor: 1.0, credit: true))
        let ninety = try XCTUnwrap(peak([s], factor: 0.90, credit: true))
        XCTAssertEqual(full, expectedPeak(load: 137, reps: 8, rir: 2, factor: 1.0, credit: true))
        XCTAssertEqual(ninety, expectedPeak(load: 137, reps: 8, rir: 2, factor: 0.90, credit: true))
        XCTAssertLessThan(ninety, full)
        XCTAssertEqual(full.truncatingRemainder(dividingBy: 2.5), 0)
        let exact = E1RMCalculator.load(for: E1RMCalculator.e1RM(load: 137, reps: 10), reps: 8, targetRIR: 2)
        XCTAssertLessThanOrEqual(full, exact * 1.025, "at most a near miss above the computed load")
    }

    func test_nextMesoSeed_fallsBackToHistory_thenZero() throws {
        let ctx = try makeContext()
        let older = session(ctx, status: .completed, daysAgo: 90, reps: [8], loads: [100], rirs: [2])
        func resolve(previous: [Session], all: [Session], fixed: Bool = false, id: String = "bench_press") -> (load: Double, source: HistorySeedLoad.SeedSource) {
            HistorySeedLoad.nextMesoSeed(for: id, goalReps: 8, targetRIR: 2, previousMeso: previous, allSessions: all,
                                         loadIncrement: 2.5, isFixedLoad: fixed, referenceDate: now)
        }
        let viaHistory = resolve(previous: [], all: [older])
        XCTAssertEqual(viaHistory.source, .history)
        XCTAssertEqual(viaHistory.load, seed([older]))
        let viaPeak = resolve(previous: [older], all: [older])
        XCTAssertEqual(viaPeak.source, .peak)
        XCTAssertEqual(viaPeak.load, peak([older]))
        let none = resolve(previous: [], all: [], id: "squat")
        XCTAssertEqual(none.source, .none)
        XCTAssertEqual(none.load, 0)
        XCTAssertEqual(HistorySeedLoad.SeedSource.peak.label(factor: 0.95), "peak95")
    }

    func test_nextMesoSeed_fixedLoad_usesLastLiftedLoad_notPeak() throws {
        let ctx = try makeContext()
        let heavy = session(ctx, status: .completed, daysAgo: 30, reps: [6], loads: [200], rirs: [1], wave: "a")
        let last = session(ctx, status: .completed, daysAgo: 2, reps: [10, 10], loads: [110, 112.5], rirs: [2, 2], wave: "b")
        let r = HistorySeedLoad.nextMesoSeed(for: "bench_press", goalReps: 8, targetRIR: 2, previousMeso: [heavy, last],
                                             allSessions: [heavy, last], loadIncrement: 2.5, isFixedLoad: true, referenceDate: now)
        XCTAssertEqual(r.source, .fixed)
        XCTAssertEqual(r.load, 112.5)
        let nothing = HistorySeedLoad.nextMesoSeed(for: "squat", goalReps: 8, targetRIR: 2, previousMeso: [], allSessions: [],
                                                   loadIncrement: 2.5, isFixedLoad: true, referenceDate: now)
        XCTAssertEqual(nothing.load, 0)
        XCTAssertEqual(nothing.source, .none)
    }

    func test_nextMesoSeed_bodyweightIsZero() throws {
        let ctx = try makeContext()
        let id = try XCTUnwrap(ExerciseCatalog.all.first { ExerciseCatalog.isBodyweight(exerciseId: $0.id) }).id
        let s = session(ctx, status: .completed, daysAgo: 1, exerciseId: id, reps: [10], loads: [25])
        let r = HistorySeedLoad.nextMesoSeed(for: id, goalReps: 8, targetRIR: 2, previousMeso: [s], allSessions: [s],
                                             loadIncrement: 2.5, isFixedLoad: false, referenceDate: now)
        XCTAssertEqual(r.load, 0)
        XCTAssertEqual(r.source, .bodyweight)
    }

    func test_roundedDown_nearMissRule() {
        func r(_ v: Double, _ inc: Double) -> Double { HistorySeedLoad.roundedDown(v, increment: inc) }
        XCTAssertEqual(r(14.9, 5), 15)
        XCTAssertEqual(r(33.1, 5), 30)
        XCTAssertEqual(r(316.0, 5), 315)
        XCTAssertEqual(r(318.5, 5), 315, "1.5 short of 320 is more than a fifth of the step")
        XCTAssertEqual(r(319.2, 5), 320)
        XCTAssertEqual(r(104, 5), 100, "exactly a fifth of the step short is not a near miss")
        XCTAssertEqual(r(104.01, 5), 105)
        XCTAssertEqual(r(315.0, 5), 315, "a whole increment stays")
        // 2.5-lb increments: the window is 0.5.
        XCTAssertEqual(r(102.0, 2.5), 100, "exactly half a step short is not a near miss")
        XCTAssertEqual(r(102.1, 2.5), 102.5)
        XCTAssertEqual(r(101.9, 2.5), 100)
        XCTAssertEqual(r(102.4, 2.5), 102.5)
        XCTAssertEqual(r(126.75, 2.5), 125)
        XCTAssertEqual(r(127.2, 2.5), 127.5)
        XCTAssertEqual(r(99.99999999, 2.5), 100)
        XCTAssertEqual(r(0, 5), 0)
        XCTAssertEqual(r(2.49, 2.5), 2.5)
        XCTAssertEqual(r(2.0, 2.5), 0, "exactly half a step short is not a near miss")
        XCTAssertEqual(r(1.0, 2.5), 0)
        XCTAssertEqual(r(42.3, 0), 42.3, "no increment, no rounding")
    }
}

// MARK: - The shared opening-load rule (nothing calls it yet)

final class OpeningLoadTests: XCTestCase {

    private let now = Date()
    private let lift = "bench_press"            // a compound lift
    private let isolation = "dumbbell_lateral_raise"

    private func makeContext() throws -> ModelContext {
        ModelContext(try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
    }

    /// One completed session holding one lift. `rirs: []` is an item with no RIR entries at all.
    private func session(_ ctx: ModelContext, _ id: String? = nil, daysAgo: Int = 1, load: [Double] = [100], reps: [Int] = [8], rirs: [Int] = [2],
                         target: Int = 2, wave: String? = "a", status: SessionStatus = .completed) -> Session {
        let item = SessionItem(order: 1, exerciseId: id ?? lift, targetReps: 8, targetSets: load.count, targetRIR: target, suggestedLoad: 0)
        item.actualLoads = load; item.actualReps = reps; item.actualRIRs = rirs; item.waveRaw = wave
        let s = Session(date: Calendar.current.date(byAdding: .day, value: -daysAgo, to: now)!, status: status, weekIndex: 1, items: [item])
        ctx.insert(s)
        return s
    }

    private func settings(_ profile: UserProfile? = nil, custom: [CustomExercise] = [], effortOff: Bool = false, allZero: Bool = false) -> OpeningLoad.Settings {
        OpeningLoad.Settings(profile: profile, customExercises: custom, effortOff: effortOff, ratingsAllZero: allZero, referenceDate: now)
    }

    /// Sized from `previous` as the previous block (and all of history).
    private func size(_ previous: [Session], _ id: String? = nil, reps: Int = 8, rir: Int = 2, role: WorkingSetFilter.Role = .backOff,
                      verdict: ExerciseVerdict? = .insufficient, start: Date? = nil, settings s: OpeningLoad.Settings? = nil) -> OpeningLoad.Sizing {
        OpeningLoad.size(for: id ?? lift, goalReps: reps, targetRIR: rir, role: role, verdict: verdict,
                         previousBlock: previous, history: previous, blockStart: start ?? now, settings: s ?? settings())
    }

    // MARK: Source RIR

    func test_source_e1RM_isLoadTimesRepsOverReserve() {
        XCTAssertEqual(E1RMCalculator.e1RM(load: 100, reps: 8, rir: 2), 100 * (1 + 8.0 / 30) / 0.95, accuracy: 1e-9)
        XCTAssertEqual(E1RMCalculator.e1RM(load: 100, reps: 8, rir: 0), E1RMCalculator.e1RM(load: 100, reps: 8), accuracy: 1e-9)
        XCTAssertEqual(E1RMCalculator.e1RM(load: 0, reps: 8, rir: 2), 0)
    }

    func test_source_usesTheLoggedRIR_belowAndAtTheTargetPlusOne() throws {
        let ctx = try makeContext()
        for logged in [0, 1, 2, 3] {
            let s = size([session(ctx, rirs: [logged], target: 2)])
            XCTAssertEqual(s.sets.first?.rir, logged)
            XCTAssertEqual(s.sets.first?.reason, .logged)
        }
    }

    func test_source_loggedRIR_isCappedAtTheSessionsTargetPlusOne() throws {
        let ctx = try makeContext()
        let four = size([session(ctx, rirs: [4], target: 2)]), three = size([session(ctx, rirs: [3], target: 2)])
        XCTAssertEqual(four.sets.first?.rir, 3)
        XCTAssertEqual(four.sets.first?.reason, .capped)
        XCTAssertEqual(four.sets.first?.loggedRIR, 4, "what was logged is kept beside what was used")
        XCTAssertEqual(four.load, three.load)
        XCTAssertEqual(size([session(ctx, rirs: [4], target: 1)]).sets.first?.rir, 2, "the cap follows that session's own target")
    }

    func test_source_notLogged_reachesTheRuleAsNotLogged_andReadsTheTarget() throws {
        let ctx = try makeContext()
        for (name, rirs) in [("unset", [RIREntry.unset]), ("no entry", [])] {
            let item = try XCTUnwrap(session(ctx, rirs: rirs, target: 3).items.first)
            XCTAssertNil(WorkingSetFilter.workingRows(of: item).first?.loggedRIR, name)
            XCTAssertEqual(WorkingSetFilter.workingRows(of: item).first?.rir, 0, "\(name): what the existing seeds read is unchanged")
            let s = size([session(ctx, rirs: rirs, target: 3)])
            XCTAssertEqual(s.sets.first?.rir, 3, name)
            XCTAssertEqual(s.sets.first?.reason, .notLogged, name)
        }
        let zero = size([session(ctx, rirs: [0], target: 3)])
        XCTAssertEqual(zero.sets.first?.rir, 0, "a logged 0 is a real 0")
        XCTAssertEqual(zero.sets.first?.reason, .logged)
    }

    func test_source_allZeroRatings_readTheTarget() throws {
        let ctx = try makeContext()
        let s = size([session(ctx, rirs: [0], target: 2)], settings: settings(allZero: true))
        XCTAssertEqual(s.sets.first?.rir, 2)
        XCTAssertEqual(s.sets.first?.reason, .allZeroRatings)
    }

    func test_source_effortTrackingOff_readsTheTarget() throws {
        let ctx = try makeContext()
        let s = size([session(ctx, rirs: [0], target: 2)], settings: settings(effortOff: true))
        XCTAssertEqual(s.sets.first?.rir, 2)
        XCTAssertEqual(s.sets.first?.reason, .effortOff)
    }

    func test_source_isolationLift_readsTheTarget_builtInAndCustom() throws {
        let ctx = try makeContext()
        XCTAssertFalse(RIREntry.isCompound(isolation))
        let s = size([session(ctx, isolation, rirs: [0], target: 2)], isolation)
        XCTAssertEqual(s.sets.first?.rir, 2)
        XCTAssertEqual(s.sets.first?.reason, .isolation)
        let fly = CustomExercise(id: "custom_t_fly", name: "Test Fly", primaryMuscleRaw: "chest", isCompound: false)
        let press = CustomExercise(id: "custom_t_press", name: "Test Press", primaryMuscleRaw: "chest", isCompound: true)
        let both = settings(custom: [fly, press])
        XCTAssertEqual(size([session(ctx, fly.id, rirs: [1])], fly.id, settings: both).sets.first?.reason, .isolation)
        XCTAssertEqual(size([session(ctx, press.id, rirs: [1])], press.id, settings: both).sets.first?.reason, .logged)
    }

    // MARK: Target and verdict share

    func test_target_isTwoAndAHalfPercentPerTargetRIR() throws {
        let ctx = try makeContext()
        // 200 x 8 with nothing left; asked for the same 8 reps with 0...4 in reserve, on a 1 lb step.
        let p = UserProfile(minLoadIncrement: 1)
        let past = session(ctx, load: [200], rirs: [0])
        XCTAssertEqual((0...4).map { size([past], rir: $0, settings: settings(p)).load }, [200, 195, 190, 185, 180])
    }

    func test_factor_insufficient_opensAtTheWholeBest() throws {
        let ctx = try makeContext()
        XCTAssertEqual(size([session(ctx, load: [200])], verdict: .insufficient).load, 200)
        XCTAssertEqual(size([session(ctx, load: [200])], verdict: nil).load, 200)
    }
    func test_factor_progressing_is95() throws {
        XCTAssertEqual(size([session(try makeContext(), load: [200])], verdict: .progressing).load, 190)
    }
    func test_factor_holding_is90() throws {
        XCTAssertEqual(size([session(try makeContext(), load: [200])], verdict: .plateaued).load, 180)
    }
    func test_factor_declining_is85() throws {
        XCTAssertEqual(size([session(try makeContext(), load: [200])], verdict: .declining).load, 170)
    }

    // MARK: Loadable weight

    func test_barWeight_landsOnTheBarPlusWholeSteps() throws {
        let ctx = try makeContext()
        let p = UserProfile(minLoadIncrement: 5); p.setLoadBase(31, exerciseId: lift)
        // 236 x 8, holding: 236 x 0.9 = 212.4 -> 31 + 36 x 5 = 211
        XCTAssertEqual(size([session(ctx, load: [236])], verdict: .plateaued, settings: settings(p)).load, 211)
    }

    func test_step_isTheLiftersOwn() throws {
        let ctx = try makeContext()
        let p = UserProfile(minLoadIncrement: 2.5); p.setLoadStep(10, exerciseId: lift)
        // 200 x 0.95 = 190 on a 10 lb step; 206 x 0.95 = 195.7 -> 190
        XCTAssertEqual(size([session(ctx, load: [206])], verdict: .progressing, settings: settings(p)).load, 190)
    }

    func test_rounding_isDown() {
        XCTAssertEqual(OpeningLoad.loadable(103.9, step: 5, unit: .lb, base: 0, cap: nil), 100)
        XCTAssertEqual(OpeningLoad.loadable(209, step: 5, unit: .lb, base: 31, cap: nil), 206)
    }
    func test_rounding_aNearMissGoesUp() {
        XCTAssertEqual(OpeningLoad.loadable(104.2, step: 5, unit: .lb, base: 0, cap: nil), 105)
        XCTAssertEqual(OpeningLoad.loadable(210.2, step: 5, unit: .lb, base: 31, cap: nil), 211)
    }

    func test_cap_holdsTheLoad_andIsRoundedDownToALoadableWeight() throws {
        let ctx = try makeContext()
        let p = UserProfile(minLoadIncrement: 5); p.setMaxLoad(150, exerciseId: lift)
        XCTAssertEqual(size([session(ctx, load: [200])], settings: settings(p)).load, 150)
        p.setLoadBase(31, exerciseId: lift)
        XCTAssertEqual(size([session(ctx, load: [200])], settings: settings(p)).load, 146, "150 cannot be loaded on a 31 lb bar in 5s")
        XCTAssertEqual(OpeningLoad.loadable(120, step: 5, unit: .lb, base: 0, cap: 150), 120, "under the cap nothing changes")
    }

    func test_belowTheBar_isTheBar() throws {
        let ctx = try makeContext()
        let p = UserProfile(minLoadIncrement: 5); p.setLoadBase(45, exerciseId: lift)
        XCTAssertEqual(size([session(ctx, load: [45])], verdict: .declining, settings: settings(p)).load, 45)
    }

    func test_aCapUnderTheBar_leavesNoLoadToWrite() {
        XCTAssertEqual(OpeningLoad.loadable(120, step: 5, unit: .lb, base: 45, cap: 40), 0, "neither above the cap nor a weight that cannot be loaded")
    }

    func test_kg_landsOnKgSteps_barAndCapIncluded() {
        let u = LoadUnit.kg
        XCTAssertEqual(u.fromStoredLb(OpeningLoad.loadable(u.toStoredLb(83.3), step: 2.5, unit: u, base: 20, cap: nil)), 82.5, accuracy: 1e-6)
        XCTAssertEqual(u.fromStoredLb(OpeningLoad.loadable(u.toStoredLb(12), step: 2.5, unit: u, base: 20, cap: nil)), 20, accuracy: 1e-6)
        XCTAssertEqual(u.fromStoredLb(OpeningLoad.loadable(u.toStoredLb(120), step: 2.5, unit: u, base: 20, cap: u.toStoredLb(101))), 100, accuracy: 1e-6)
    }

    // MARK: Bodyweight and fixed loads

    func test_bodyweight_isZero() throws {
        let ctx = try makeContext()
        let id = try XCTUnwrap(ExerciseCatalog.builtIn.first { ExerciseCatalog.isBodyweight(exerciseId: $0.id) }).id
        let s = size([session(ctx, id, load: [25])], id)
        XCTAssertEqual(s.load, 0)
        XCTAssertEqual(s.source, .bodyweight)
    }

    func test_fixedLoad_isTheLastLiftedLoad_untouchedByStepBarOrCap() throws {
        let ctx = try makeContext()
        let p = UserProfile(minLoadIncrement: 5)
        p.setProgressionExempt(true, exerciseId: lift); p.setMaxLoad(100, exerciseId: lift); p.setLoadBase(31, exerciseId: lift)
        let s = size([session(ctx, daysAgo: 30, load: [200]), session(ctx, daysAgo: 2, load: [112.5])], verdict: .declining, settings: settings(p))
        XCTAssertEqual(s.load, 112.5)
        XCTAssertEqual(s.source, .fixed)
    }

    // MARK: The whole rule

    /// Same reps, same RIR, no verdict: the load that was lifted, at every rep count and RIR, compound or not, on a plain step or a bar.
    func test_roundTrip_sameRepsSameRIR_insufficient_givesTheSameLoad() throws {
        let ctx = try makeContext()
        let bar = UserProfile(minLoadIncrement: 5); bar.setLoadBase(31, exerciseId: lift)
        for reps in [3, 5, 8, 12, 20] {
            for rir in 0...4 {
                for load in [45.0, 137.5, 200, 685] {
                    XCTAssertEqual(size([session(ctx, load: [load], reps: [reps], rirs: [rir], target: rir)], reps: reps, rir: rir).load, load, accuracy: 1e-9, "\(load) x \(reps) @ \(rir)")
                }
                XCTAssertEqual(size([session(ctx, load: [246], reps: [reps], rirs: [rir], target: rir)], reps: reps, rir: rir, settings: settings(bar)).load, 246, accuracy: 1e-9)
                XCTAssertEqual(size([session(ctx, isolation, load: [35], reps: [reps], rirs: [], target: rir)], isolation, reps: reps, rir: rir).load, 35, accuracy: 1e-9)
            }
        }
    }

    func test_previousBlocksBestSet_winsOverHistory_andHistoryIsAveragedWithNoShare() throws {
        let ctx = try makeContext()
        let old = session(ctx, daysAgo: 100, load: [300]), a = session(ctx, daysAgo: 12, load: [180]), b = session(ctx, daysAgo: 5, load: [200])
        let peak = OpeningLoad.size(for: lift, goalReps: 8, targetRIR: 2, verdict: .insufficient, previousBlock: [a, b], history: [old, a, b], blockStart: now, settings: settings())
        XCTAssertEqual(peak.source, .peak)
        XCTAssertEqual(peak.load, 200)
        XCTAssertEqual(peak.sets.map(\.load), [200])
        let fallback = OpeningLoad.size(for: lift, goalReps: 8, targetRIR: 2, verdict: .declining, previousBlock: [], history: [a], blockStart: now, settings: settings())
        XCTAssertEqual(fallback.source, .history)
        XCTAssertEqual(fallback.load, 180, "a verdict describes the previous block: it does not discount older history")
        let blended = OpeningLoad.size(for: lift, goalReps: 8, targetRIR: 2, verdict: nil, previousBlock: [], history: [old, a, b], blockStart: now, settings: settings())
        XCTAssertGreaterThan(blended.load, 180); XCTAssertLessThan(blended.load, 240)
        XCTAssertEqual(size([]).source, .none)
        XCTAssertEqual(size([]).load, 0)
    }

    // MARK: Time since the lift was last trained

    func test_time_0to14Days_isUncut() throws {
        let ctx = try makeContext()
        for d in [0, 1, 14] {
            XCTAssertEqual(OpeningLoad.timeFactor(daysSinceLastSet: d), 1.0)
            XCTAssertEqual(size([session(ctx, daysAgo: d, load: [200])]).load, 200, "\(d) days")
        }
        XCTAssertEqual(OpeningLoad.timeFactor(daysSinceLastSet: nil), 1.0)
    }
    func test_time_15to28Days_is95() throws {
        let ctx = try makeContext()
        for d in [15, 28] {
            XCTAssertEqual(OpeningLoad.timeFactor(daysSinceLastSet: d), 0.95)
            XCTAssertEqual(size([session(ctx, daysAgo: d, load: [200])]).load, 190, "\(d) days")
        }
    }
    func test_time_over28Days_is90() throws {
        let ctx = try makeContext()
        for d in [29, 56, 300] {
            XCTAssertEqual(OpeningLoad.timeFactor(daysSinceLastSet: d), 0.90)
            XCTAssertEqual(size([session(ctx, daysAgo: d, load: [200])]).load, 180, "\(d) days")
        }
    }

    private func load(_ combination: OpeningLoad.Combination, _ verdict: ExerciseVerdict, daysAgo: Int) throws -> Double {
        var s = settings(UserProfile(minLoadIncrement: 1)); s.combination = combination
        return size([session(try makeContext(), daysAgo: daysAgo, load: [1000])], verdict: verdict, settings: s).load
    }
    func test_combination_product_appliesBothCuts() throws {
        XCTAssertEqual(try load(.product, .progressing, daysAgo: 20), 902, "0.95 x 0.95")
        XCTAssertEqual(try load(.product, .plateaued, daysAgo: 40), 810, "0.90 x 0.90")
        XCTAssertEqual(try load(.product, .declining, daysAgo: 20), 807, "0.85 x 0.95")
        XCTAssertEqual(try load(.product, .declining, daysAgo: 5), 850)
    }
    func test_combination_minimum_appliesTheDeeperCutOnly() throws {
        XCTAssertEqual(try load(.minimum, .progressing, daysAgo: 20), 950, "0.95 and 0.95")
        XCTAssertEqual(try load(.minimum, .progressing, daysAgo: 40), 900, "the time cut is deeper")
        XCTAssertEqual(try load(.minimum, .declining, daysAgo: 40), 850, "the verdict cut is deeper")
        XCTAssertEqual(try load(.minimum, .declining, daysAgo: 5), 850)
    }

    func test_time_countsFromTheLastWorkingSetOfAnyKind_notFromTheSource() throws {
        let ctx = try makeContext()
        let source = session(ctx, daysAgo: 60, load: [200])
        XCTAssertEqual(size([source]).load, 180)
        let deload = session(ctx, daysAgo: 5, load: [100], wave: "deload")
        let s = size([source, deload])
        XCTAssertEqual(s.sets.map(\.load), [200], "still sized from the working block")
        XCTAssertEqual(s.daysSinceLastSet, 5)
        XCTAssertEqual(s.load, 200)
        XCTAssertEqual(size([source, session(ctx, daysAgo: 5, load: [200], status: .planned)]).load, 180, "a session not done does not count")
        XCTAssertEqual(size([source, session(ctx, "hack_squat", daysAgo: 5, load: [200])]).load, 180, "nor does another lift")
    }

    func test_time_isMeasuredToTheBlockStart() throws {
        let ctx = try makeContext()
        let s = size([session(ctx, daysAgo: 5, load: [200])], start: Calendar.current.date(byAdding: .day, value: 12, to: now)!)
        XCTAssertEqual(s.daysSinceLastSet, 17)
        XCTAssertEqual(s.load, 190)
    }

    func test_time_cutsAnOlderHistorySource_butNotAFixedLoad() throws {
        let ctx = try makeContext()
        let old = session(ctx, daysAgo: 40, load: [200])
        XCTAssertEqual(OpeningLoad.size(for: lift, goalReps: 8, targetRIR: 2, verdict: .declining, previousBlock: [], history: [old], blockStart: now, settings: settings()).load, 180)
        let p = UserProfile(minLoadIncrement: 5); p.setProgressionExempt(true, exerciseId: lift)
        XCTAssertEqual(size([old], settings: settings(p)).load, 200)
    }

    func test_whatDoesNotCount_isNotASource() throws {
        let ctx = try makeContext()
        let real = session(ctx, load: [100])
        let inserted = session(ctx, load: [200]); inserted.insertedDeload = true
        let reduced = session(ctx, load: [200]); reduced.isReduced = true
        let maintenance = session(ctx, load: [200])
        let block = MesoBlock(name: "M", startDate: now, status: .archived, totalWeeks: 4, isMaintenance: true); ctx.insert(block); maintenance.meso = block
        for (name, s) in [("planned", session(ctx, load: [200], status: .planned)), ("deload week", session(ctx, load: [200], wave: "deload")),
                          ("inserted deload", inserted), ("reduced", reduced), ("maintenance", maintenance)] {
            XCTAssertEqual(size([real, s]).load, 100, name)
        }
        XCTAssertEqual(size([session(ctx, load: [100, 40], reps: [8, 60], rirs: [2, 2])]).load, 100, "a warm-up is not a source")
    }

    func test_topRole_readsTopRows_atTheTopSetsOwnTarget() throws {
        let ctx = try makeContext()
        let s = session(ctx, load: [200, 200, 260], reps: [8, 8, 4], rirs: [2, 2, RIREntry.unset], target: 2)
        let item = try XCTUnwrap(s.items.first)
        item.setRolesBySet = SessionItem.roles(backOffs: 2, tops: 1); item.topRIR = 1
        let top = size([s], reps: 4, rir: 1, role: .top)
        XCTAssertEqual(top.load, 260)
        XCTAssertEqual(top.sets.first?.rir, 1, "a top set not logged reads the top set's target")
        XCTAssertEqual(size([s]).load, 200, "back-offs are sized from back-offs")
    }
}

// MARK: - Impact report: the app's opening loads against the shared rule (report only)

/// Runs only when TEST_RUNNER_EP_OPENING_BACKUPS (comma-separated paths) is set; optional TEST_RUNNER_EP_OPENING_REPORT is a file for the rows (TSV).
///
/// For every block start in each backup, on an in-memory copy cut back to what existed at the start: the loads "Start next meso" and the
/// prepared wave block open at, from the app's own functions, beside `OpeningLoad.size`. Steps, bars, caps, fixed loads and the
/// effort setting are the backup's (they carry no dates). Deload items are left out: `DeloadRule` is not part of this change.
///
/// Flags. A: the new load asks for a higher e1RM than the best the lifter has shown, both read by the rule's own RIR (a: against the best
/// with no reserve credited). B: above the max load. C: not loadable. B and C must be 0. D: more than 10% above the old load. E: the lifter trained
/// the lift in week 1 of the block that started then (column week1: same or other target reps | load | reps | RIR of the first working set).
///
/// sourceDays / lastDays: days from the (newest) source set, and from the lift's last working set of any kind, to the block start. firstSet: the first
/// working set of the lift in week 1 (date | load | reps | logged RIR | target RIR). supports / supportsBest: the load that set, or the best set of its
/// session, supports at the row's reps and RIR by the rule's own conversion.
///
/// new is the rule without the time factor (the flags A and D read it); newProduct and newMinimum are the rule with it, under each `Combination`. B and C check all three.
@MainActor
final class OpeningLoadImpactReportTests: XCTestCase {

    private struct Row {
        let path: String, id: String, role: WorkingSetFilter.Role, reps: Int, rir: Int, old: Double, oldSource: String
    }
    private struct Lifted { let targetReps: Int, load: Double, reps: Int, rir: Int? }
    /// The first working set of a lift's first session in week 1, and the best e1RM of that session's working sets (`rirUsed` decides the RIR).
    private struct FirstSet { let date: Date, load: Double, reps: Int, logged: Int?, target: Int, sessionSets: [WorkingSetFilter.Row] }

    func test_report_everyBlockStart_oldVersusNew() throws {
        guard let list = ProcessInfo.processInfo.environment["EP_OPENING_BACKUPS"], !list.isEmpty else {
            throw XCTSkip("set TEST_RUNNER_EP_OPENING_BACKUPS (comma-separated); optional TEST_RUNNER_EP_OPENING_REPORT")
        }
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore() }
        var tsv = [["backup", "start", "path", "lift", "role", "reps", "rir", "old", "oldSource", "new", "pct", "newSource", "verdict", "sets", "bestSame", "bestReps", "implied",
                    "flags", "cappedSource", "cappedAll", "allSets", "week1",
                    "sourceDays", "lastDays", "firstSet", "supports", "supportsBest",
                    "newProduct", "newMinimum", "timeFactor"].joined(separator: "\t")]
        func out(_ s: String) { print("OPENING| \(s)") }
        defer { if let p = ProcessInfo.processInfo.environment["EP_OPENING_REPORT"], !p.isEmpty { try? tsv.joined(separator: "\n").write(toFile: p, atomically: true, encoding: .utf8) } }
        let cal = Calendar.current, day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
        func n(_ x: Double) -> String { LoadFormatter.number(x) }

        var counts: [String: Int] = [:], sources = 0, cappedSources = 0
        for path in list.split(separator: ",").map(String.init) {
            let url = URL(fileURLWithPath: path), name = url.deletingPathExtension().lastPathComponent
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let exported = try XCTUnwrap((object["exportedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
            var starts: [Date] = []
            var index = 0
            repeat {
                let container = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
                _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: container)
                let ctx = ModelContext(container)
                EffortTracking.sync(in: ctx)      // the backup's own effort setting, as at launch
                let blocks = try ctx.fetch(FetchDescriptor<MesoBlock>())
                if index == 0 { starts = blocks.filter { !$0.isMaintenance }.map(\.startDate).sorted() }
                guard index < starts.count else { out("\(name): no block"); break }
                let start = cal.startOfDay(for: starts[index]); index += 1
                let clock = min(start, exported)

                // What the block starting here lifted first, per lift, in its first week.
                var week1: [String: [Lifted]] = [:], first: [String: FirstSet] = [:]
                if let own = blocks.first(where: { !$0.isMaintenance && cal.startOfDay(for: $0.startDate) == start }) {
                    for s in own.sessions.filter({ $0.weekIndex == 1 && $0.status == .completed }).sorted(by: { $0.date < $1.date }) {
                        for i in s.items {
                            guard let r = WorkingSetFilter.workingRows(of: i, role: .backOff).first else { continue }
                            let id = ExerciseCatalog.canonicalExerciseId(for: i.exerciseId)
                            if first[id] == nil {
                                first[id] = FirstSet(date: s.date, load: r.load, reps: r.reps, logged: r.loggedRIR, target: i.targetRIR, sessionSets: WorkingSetFilter.workingRows(of: i, role: .backOff))
                            }
                            week1[id, default: []].append(Lifted(targetReps: i.targetReps, load: r.load, reps: r.reps, rir: r.loggedRIR))
                        }
                    }
                }

                // Cut back to the start: later blocks go, and so does anything done on or after it.
                let later = blocks.filter { cal.startOfDay(for: $0.startDate) >= start }
                let laterIDs = Set(later.map(\.persistentModelID))
                for s in try ctx.fetch(FetchDescriptor<Session>()) where laterIDs.contains(s.meso?.persistentModelID ?? s.persistentModelID) || (s.date >= start && (s.status != .planned || s.meso == nil)) { ctx.delete(s) }
                for b in later { ctx.delete(b) }
                try ctx.save()
                let previous = PreviousBlock.resolve(in: ctx)
                for b in try ctx.fetch(FetchDescriptor<MesoBlock>()) { b.status = b === previous ? .active : .archived }
                try ctx.save()

                let history = try ctx.fetch(FetchDescriptor<Session>())
                let profile = try ctx.fetch(FetchDescriptor<UserProfile>()).first
                let unit = profile?.loadUnit ?? .lb
                let lastDone = history.filter { $0.status == .completed && $0.countsAsPerformance }.max { $0.date < $1.date }
                let allZero = CoachingEngine.lifterRatingsUninformative(asOf: lastDone, allSessions: history, policy: .shipped)
                let verdicts = Dictionary((previous.flatMap { p in
                    MesoPerformanceAnalyzer.analyze(meso: p, allPriorSessions: history.filter { $0.meso?.persistentModelID != p.persistentModelID }, bodyWeight: profile?.bodyWeight)
                }?.exerciseSummaries ?? []).map { ($0.exerciseId, $0.verdict) }, uniquingKeysWith: { a, _ in a })
                let previousSessions = previous?.sessions ?? []

                // Old loads, from the app. One row per load it computes: lift, role, reps, RIR.
                var rows: [Row] = []
                var seen = Set<String>()
                func add(_ r: Row) {
                    if seen.insert("\(r.path)|\(ExerciseCatalog.canonicalExerciseId(for: r.id))|\(r.role)|\(r.reps)|\(r.rir)").inserted { rows.append(r) }
                }
                if let previous {
                    let plan = SessionItemEditService.planNextMeso(meso: previous, name: "Next", startDate: start, endOldMesoNow: true, context: ctx, now: clock)
                    if !plan.refusals.isEmpty { out("\(name) \(day.string(from: start)): Start next meso refusals \(plan.refusals), \(plan.sessions.count) sessions planned") }
                    for s in plan.sessions where s.letter != "deload" {
                        for i in s.items where !i.isBodyweight {
                            add(Row(path: "next", id: i.exerciseId, role: .backOff, reps: i.targetReps, rir: i.targetRIR, old: i.seed, oldSource: i.seedSource.label(factor: i.seedFactor ?? 1)))
                            if i.topCount > 0 {
                                add(Row(path: "next", id: i.exerciseId, role: .top, reps: i.topRepMin ?? i.targetReps, rir: i.topRIR ?? i.targetRIR, old: i.topSeed, oldSource: "top"))
                            }
                        }
                    }
                }
                // The wave block, sized as the app does when it is loaded (or previewed), and again as it does when a scheduled one starts.
                // The load is read off the written item.
                var friday = start
                while cal.component(.weekday, from: friday) != PreparedWaveProgram.trainingWeekdays[0] { friday = cal.date(byAdding: .day, value: 1, to: friday)! }
                try PreparedProgramSeeder.schedule(startDate: friday, deloadFirst: false, context: ctx, now: cal.date(byAdding: .day, value: -1, to: clock)!)
                let wave = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
                let custom = try ctx.fetch(FetchDescriptor<CustomExercise>())
                for (wavePath, rule) in [("wave-loaded", PreparedProgramSeeder.OpeningLoadRule.current), ("wave-scheduled", ScheduledBlockService.activationRule)] {
                    let sized = PreparedProgramSeeder.sizeOpeningLoads(of: wave, previous: previous, context: ctx, now: clock, rule: rule)
                    for s in wave.sessions.sorted(by: { $0.date < $1.date }) {
                        for i in s.items.sorted(by: { $0.order < $1.order }) where i.waveRaw?.lowercased() != "deload" && !ExerciseCatalog.isBodyweight(exerciseId: i.exerciseId, customExercises: custom) {
                            let src = sized.sources.first { !$0.isDeload && ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: i.exerciseId) && $0.reps == i.targetReps && $0.rir == i.targetRIR }
                            XCTAssertTrue((src?.load ?? 0) == 0 || src?.load == i.suggestedLoad, "the load the app computed is the one it wrote: \(i.exerciseId)")
                            add(Row(path: wavePath, id: i.exerciseId, role: .backOff, reps: i.targetReps, rir: i.targetRIR, old: i.suggestedLoad, oldSource: src?.source ?? "?"))
                        }
                    }
                }

                let settings = OpeningLoad.Settings(profile: profile, customExercises: custom, effortOff: EffortTracking.mode == .off, ratingsAllZero: allZero, referenceDate: clock)
                out("\(name) \(day.string(from: start)): previous \(previous?.name ?? "none"), effort \(EffortTracking.mode.rawValue), all-zero ratings \(allZero), \(rows.count) loads")

                for r in rows {
                    let canonical = ExerciseCatalog.canonicalExerciseId(for: r.id), verdict = verdicts[canonical]
                    func sized(_ c: OpeningLoad.Combination) -> OpeningLoad.Sizing {
                        var s = settings; s.combination = c
                        return OpeningLoad.size(for: r.id, goalReps: r.reps, targetRIR: r.rir, role: r.role, verdict: verdict, previousBlock: previousSessions, history: history, blockStart: start, settings: s)
                    }
                    let product = sized(.product), minimum = sized(.minimum)
                    // `new` is the rule WITHOUT the time factor: the same source, the verdict's share alone.
                    let withoutTime: Double = {
                        guard product.source == .peak || product.source == .history else { return product.load }
                        let e1RM = product.source == .peak ? product.sets[0].e1RM : E1RMCalculator.decayWeightedE1RM(from: product.sets.map { ($0.e1RM, $0.date) }, referenceDate: clock)
                        return OpeningLoad.loadable(E1RMCalculator.load(for: e1RM, reps: r.reps, targetRIR: r.rir) * product.verdictFactor, step: UserProfile.loadStep(for: r.id, profile: profile, unit: unit), unit: unit,
                                                    base: UserProfile.loadBase(for: r.id, profile: profile), cap: UserProfile.effectiveMaxLoad(for: r.id, profile: profile, customExercises: custom))
                    }()
                    let new = OpeningLoad.Sizing(load: withoutTime, source: product.source, factor: product.verdictFactor, sets: product.sets)

                    // Everything the lifter has shown on the lift: every completed working set, deloads, maintenance and top sets included.
                    let compound = custom.first { $0.id == canonical }?.resolvedIsCompound ?? RIREntry.isCompound(canonical)
                    var bestSame = 0.0, bestReps = 0.0, capped = 0, all = 0
                    var lastDate: Date?
                    for s in history where s.status == .completed {
                        for i in s.items where ExerciseCatalog.canonicalExerciseId(for: i.exerciseId) == canonical {
                            for w in WorkingSetFilter.workingRows(of: i) {
                                lastDate = max(lastDate ?? s.date, s.date)
                                let used = OpeningLoad.rirUsed(logged: w.loggedRIR, target: w.isTop ? (i.topRIR ?? i.targetRIR) : i.targetRIR, isCompound: compound, effortOff: settings.effortOff, ratingsAllZero: allZero)
                                bestSame = max(bestSame, E1RMCalculator.e1RM(load: w.load, reps: w.reps, rir: used.rir))
                                bestReps = max(bestReps, E1RMCalculator.e1RM(load: w.load, reps: w.reps))
                                all += 1; if used.reason == .capped { capped += 1 }
                            }
                        }
                    }
                    let implied = E1RMCalculator.e1RM(load: new.load, reps: r.reps, rir: r.rir)
                    let step = UserProfile.loadStep(for: r.id, profile: profile, unit: unit), base = UserProfile.loadBase(for: r.id, profile: profile)
                    let steps = [new.load, product.load, minimum.load].map { (unit.fromStoredLb($0) - base) / step }
                    let sizedByRule = new.source == .peak || new.source == .history
                    var flags: [String] = []
                    if implied > bestSame * (1 + 1e-9) { flags.append("A") }
                    if implied > bestReps * (1 + 1e-9) { flags.append("a") }
                    if let cap = UserProfile.effectiveMaxLoad(for: r.id, profile: profile, customExercises: custom), max(new.load, product.load, minimum.load) > cap + 1e-6 { flags.append("B") }
                    if sizedByRule && (min(new.load, product.load, minimum.load) <= 0 || steps.contains { $0 < -1e-6 || abs($0 - $0.rounded()) > 1e-6 }) { flags.append("C") }
                    if r.old > 0 && new.load > r.old * 1.1 + 1e-9 { flags.append("D") }
                    let lifted = week1[canonical].flatMap { l in l.first { $0.targetReps == r.reps } ?? l.first }
                    if lifted != nil { flags.append("E") }
                    for f in flags { counts[f, default: 0] += 1 }
                    sources += new.sets.count; cappedSources += new.sets.filter { $0.reason == .capped }.count
                    XCTAssertFalse(flags.contains("B"), "above the cap: \(name) \(r)")
                    XCTAssertFalse(flags.contains("C"), "not loadable: \(name) \(r) \(new.load)")
                    // Days before the block start, and what the first set lifted in week 1 supports at this row's reps and RIR, as a loadable weight.
                    func days(_ d: Date?) -> String { d.map { "\(cal.dateComponents([.day], from: cal.startOfDay(for: $0), to: start).day ?? 0)" } ?? "" }
                    func supports(_ load: Double, _ reps: Int, _ logged: Int?, _ target: Int) -> Double {
                        let used = OpeningLoad.rirUsed(logged: logged, target: target, isCompound: compound, effortOff: settings.effortOff, ratingsAllZero: allZero).rir
                        return OpeningLoad.loadable(E1RMCalculator.load(for: E1RMCalculator.e1RM(load: load, reps: reps, rir: used), reps: r.reps, targetRIR: r.rir), step: step, unit: unit, base: base,
                                                    cap: UserProfile.effectiveMaxLoad(for: r.id, profile: profile, customExercises: custom))
                    }
                    if sizedByRule { XCTAssertEqual(product.daysSinceLastSet.map(String.init) ?? "", days(lastDate), "\(r)") }
                    let f = first[canonical]
                    let sets = new.sets.sorted { ($0.date, $0.load) < ($1.date, $1.load) }.map { "\(day.string(from: $0.date)) \(n($0.load))x\($0.reps) logged \($0.loggedRIR.map(String.init) ?? "-") target \($0.targetRIR) used \($0.rir) \($0.reason.rawValue)" }
                    tsv.append([name, day.string(from: start), r.path, ExerciseCatalog.displayName(for: r.id), "\(r.role)", "\(r.reps)", "\(r.rir)", "\(r.old)", r.oldSource, "\(new.load)",
                                r.old > 0 ? String(format: "%.2f", (new.load / r.old - 1) * 100) : "", new.source.label(factor: new.factor), verdict.map { "\($0)" } ?? "none",
                                sets.joined(separator: "; "), String(format: "%.2f", bestSame), String(format: "%.2f", bestReps), String(format: "%.2f", implied), flags.joined(separator: ","),
                                "\(new.sets.filter { $0.reason == .capped }.count)", "\(capped)", "\(all)",
                                lifted.map { "\($0.targetReps == r.reps ? "same" : "other")|\($0.load)|\($0.reps)|\($0.rir.map(String.init) ?? "-")" } ?? "",
                                days(new.sets.map(\.date).max()), days(lastDate),
                                f.map { "\(day.string(from: $0.date))|\(n($0.load))|\($0.reps)|\($0.logged.map(String.init) ?? "-")|\($0.target)" } ?? "",
                                f.map { "\(supports($0.load, $0.reps, $0.logged, $0.target))" } ?? "",
                                f.map { f in "\(f.sessionSets.map { supports($0.load, $0.reps, $0.loggedRIR, f.target) }.max() ?? 0)" } ?? "",
                                "\(product.load)", "\(minimum.load)", "\(product.timeFactor)"].joined(separator: "\t"))
                }
            } while index < starts.count
        }
        out("\(tsv.count - 1) rows; A \(counts["A"] ?? 0) (against the best with no reserve credited: \(counts["a"] ?? 0)), B \(counts["B"] ?? 0), C \(counts["C"] ?? 0), D \(counts["D"] ?? 0), E \(counts["E"] ?? 0); source RIRs capped \(cappedSources) of \(sources)")
    }
}
