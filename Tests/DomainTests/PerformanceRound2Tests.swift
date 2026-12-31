import XCTest
import SwiftData
import SwiftUI
@testable import ElitePerformance

/// `ExerciseCatalog.all` is asked once or more per logged item: it is built once, and again only when the stored custom exercises change.
@MainActor
final class CatalogCacheTests: XCTestCase {
    private var sandbox: DefaultsSandbox!

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws { sandbox.restore() }

    func test_askingAgain_doesNotBuildTheListAgain() {
        let first = ExerciseCatalog.all
        let built = ExerciseCatalog.mergeCount
        for _ in 0..<20 { XCTAssertEqual(ExerciseCatalog.all.map(\.id), first.map(\.id)) }
        _ = ExerciseCatalog.isBodyweight(exerciseId: "bench_press")
        XCTAssertEqual(ExerciseCatalog.mergeCount, built)
    }

    func test_aChangeToTheStoredCustomExercises_showsAtOnce() throws {
        UserDefaults.standard.removeObject(forKey: "custom_exercises_v2")
        let before = ExerciseCatalog.all
        let one = try XCTUnwrap(before.first)
        let custom = CatalogExercise(id: "cache_test_lift", name: "Cache Test Lift", primaryMuscle: one.primaryMuscle,
                                     isCompound: false, isBodyweight: true)
        UserDefaults.standard.set(try JSONEncoder().encode([custom]), forKey: "custom_exercises_v2")
        XCTAssertEqual(ExerciseCatalog.all.map(\.id), before.map(\.id) + ["cache_test_lift"])
        XCTAssertTrue(ExerciseCatalog.isBodyweight(exerciseId: "cache_test_lift"))

        UserDefaults.standard.removeObject(forKey: "custom_exercises_v2")
        XCTAssertEqual(ExerciseCatalog.all.map(\.id), before.map(\.id))
        XCTAssertFalse(ExerciseCatalog.isBodyweight(exerciseId: "cache_test_lift"))
    }
}

// MARK: - The coach line's history inputs

/// What a Log's coach line reads from history is read once per screen, is the same as reading everything, and is read again after a
/// save the screen did not make.
@MainActor
final class CoachInputsTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!

    override func setUp() async throws { sandbox = DefaultsSandbox(); EffortTracking.mode = .detailed }
    override func tearDown() async throws { sandbox.restore() }

    private let lifts = ["bench_press", "barbell_curl", "lat_pulldown"]
    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    /// Thirty completed sessions of a three-lift rotation (two lifts each, waves A and B), then today's, with bench and curl.
    private func world() throws -> (ModelContext, Session, SessionScreenViewModel) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = c.mainContext
        let block = MesoBlock(name: "Synthetic", startDate: day(-40), status: .active)
        ctx.insert(block)
        func item(_ id: String, _ order: Int, wave: String) -> SessionItem {
            let i = SessionItem(order: order, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, repMin: 6, repMax: 10)
            i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [100, 100, 100]; i.plannedRIRsBySet = [2, 2, 2]
            i.waveRaw = wave
            return i
        }
        for n in 0..<31 {
            let done = n < 30
            let wave = (n / 3) % 2 == 0 ? "a" : "b"
            let ids = done ? [lifts[n % 3], lifts[(n + 1) % 3]] : [lifts[0], lifts[1]]
            let items = ids.enumerated().map { item($1, $0 + 1, wave: wave) }
            if done {
                for i in items {
                    i.actualReps = [8, 8, n % 5 == 0 ? 4 : 8]; i.actualLoads = [95 + Double(n), 95 + Double(n), 95 + Double(n)]
                    i.actualRIRs = [2, 2, 2]; i.isCompleted = true
                }
            }
            let s = Session(date: day(n - 30), status: done ? .completed : .planned, weekIndex: n / 3 + 1, dayLabel: "Day \(n % 3 + 1)", items: items)
            s.meso = block; s.programIndex = n + 1
            ctx.insert(s)
        }
        try ctx.save()
        let today = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.status == .planned })
        return (ctx, today, SessionScreenViewModel(session: today))
    }

    private func log(_ vm: SessionScreenViewModel, _ row: Int, _ set: Int, _ ctx: ModelContext) {
        let id = vm.exercises[row].id
        vm.updateActualLoad(exerciseID: id, setIndex: set, text: "125")
        vm.updateActualReps(exerciseID: id, setIndex: set, text: "8")
        vm.updateActualRIR(exerciseID: id, setIndex: set, text: "2")
        vm.handleSetLogged(exerciseID: id, setIndex: set, context: ctx)
    }

    private func fresh(_ vm: SessionScreenViewModel, _ row: Int, _ today: Session, _ ctx: ModelContext) throws -> String {
        let item = try XCTUnwrap(SessionScreenViewModel.sessionItem(for: vm.exercises[row], in: today))
        return SessionScreenViewModel.coachLine(for: item, in: today, context: ctx)
    }

    func test_severalLogs_fetchAndIndexTheHistoryOnce() throws {
        let (ctx, _, vm) = try world()
        for (row, set) in [(0, 1), (0, 2), (0, 3), (1, 1), (1, 2)] { log(vm, row, set, ctx) }
        XCTAssertEqual(vm.coachHistory.fetches, 1)
        XCTAssertEqual(vm.coachHistory.indexings, 1)
    }

    /// The per-lift list gives a projection and a clean count exactly what every session gives them.
    func test_oneLiftsPastSessions_giveWhatEverySessionGives() throws {
        let (ctx, today, _) = try world()
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let history = CoachHistory()
        let active = LoadProjectionService.activeMesoSessionIDs(from: ctx)
        let now = Date()      // the decay weighting reads it: both sides must read the same moment
        for lift in lifts {
            let past = history.past(lift, for: today, allSessions: all, now: now)
            XCTAssertLessThan(past.count, all.count)
            for wave in ["a", "b", nil] as [String?] {
                func project(_ sessions: [Session]) -> String {
                    String(describing: LoadProjectionService.project(exerciseId: lift, targetReps: 8, targetRIR: 2, repMin: 6, repMax: 10, currentWaveRaw: wave,
                                                                     allSessions: sessions, activeMesoSessionIDs: active, referenceDate: now))
                }
                XCTAssertEqual(project(past), project(all), "\(lift) \(wave ?? "-")")
                XCTAssertEqual(LoadProjectionService.consecutiveCleanCount(exerciseId: lift, waveRaw: wave, repMin: 6, allSessions: past),
                               LoadProjectionService.consecutiveCleanCount(exerciseId: lift, waveRaw: wave, repMin: 6, allSessions: all), "\(lift) \(wave ?? "-")")
            }
        }
    }

    /// A past session corrected elsewhere and saved: the next Log's line is the one computed with nothing kept.
    func test_aSaveFromElsewhere_isReadAgain() throws {
        let (ctx, today, vm) = try world()
        log(vm, 0, 1, ctx)
        let bench = try XCTUnwrap(today.items.first { $0.order == 1 })
        let kept = vm.coachHistory.cleanCount(for: bench, in: today, allSessions: vm.coachHistory.sessions(in: ctx), now: Date(), ratingsUninformative: false)
        for s in try ctx.fetch(FetchDescriptor<Session>()) where s.status == .completed {
            for i in s.items where i.exerciseId == "bench_press" { i.actualReps = i.actualReps.map { _ in kept > 0 ? 3 : 8 } }
        }
        try ctx.save()
        let after = vm.coachHistory.cleanCount(for: bench, in: today, allSessions: vm.coachHistory.sessions(in: ctx), now: Date(), ratingsUninformative: false)
        XCTAssertNotEqual(after, kept, "the correction changes the count")
        log(vm, 0, 2, ctx)
        XCTAssertEqual(vm.exercises[0].coachMessage, try fresh(vm, 0, today, ctx))
        XCTAssertEqual(vm.coachHistory.fetches, 2)
    }
}

// MARK: - How much history a lookup reads

/// The lookups that keep a few sessions out of the whole history read no more of it than they need, and find what reading it all finds.
@MainActor
final class HistoryReadingTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!

    override func setUp() async throws { sandbox = DefaultsSandbox(); EffortTracking.mode = .detailed }
    override func tearDown() async throws { sandbox.restore() }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Calendar.current.startOfDay(for: Date()))! }
    private let days = [["bench_press", "barbell_curl"], ["lat_pulldown", "back_squat"], ["overhead_press", "barbell_row"]]

    /// Sixty completed sessions of a three-day rotation, then today's and four planned ones.
    private func world() throws -> (ModelContext, Session, [Session]) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = c.mainContext
        let block = MesoBlock(name: "Synthetic", startDate: day(-80), status: .active)
        ctx.insert(block)
        for n in 0..<65 {
            let done = n < 60
            let items = days[n % 3].enumerated().map { order, id -> SessionItem in
                let i = SessionItem(order: order + 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, repMin: 6, repMax: 10)
                i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [100, 100, 100]; i.plannedRIRsBySet = [2, 2, 2]
                i.waveRaw = "a"
                if done { i.actualReps = [8, 8, 8]; i.actualLoads = [100, 100, 100]; i.actualRIRs = [2, 2, 2]; i.isCompleted = true }
                return i
            }
            let s = Session(date: day(n - 60), status: done ? .completed : .planned, weekIndex: n / 3 + 1, dayLabel: "Day \(n % 3 + 1)", items: items)
            s.meso = block; s.programIndex = n + 1
            ctx.insert(s)
        }
        try ctx.save()
        let all = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))
        return (ctx, all[60], all)
    }

#if DEBUG       // the counter it reads is in debug builds only
    func test_theTwoLatestPerformedSessions_areFoundWithoutReadingTheRest() throws {
        let (ctx, today, all) = try world()
        all[59].isReduced = true                                    // the newest counts for nothing,
        for i in all[58].items { i.actualReps = [] }                // the one before has nothing logged,
        all[56].date = all[57].date                                 // and two share a moment
        try ctx.save()
        let everyOne = Array(all.filter { $0 !== today && $0.isPerformed && $0.countsAsPerformance && $0.date <= today.date }
            .sorted { $0.date > $1.date }.prefix(2))

        WorkCounter.loggedSetReads = 0
        let found = CoachingEngine.performedBefore(today, in: all)
        XCTAssertLessThanOrEqual(WorkCounter.loggedSetReads, 3, "the two that qualify and the empty one before them")
        XCTAssertEqual(found.map(\.persistentModelID), everyOne.map(\.persistentModelID))
    }
#endif

#if DEBUG       // the counter it reads is in debug builds only
    func test_theLastLetterCaptions_readOnlyTheSameDaysSessions() throws {
        let (_, today, all) = try world()
        let sameDay = all.filter { $0.dayLabel == today.dayLabel && $0.date < today.date }.count
        WorkCounter.loggedSetReads = 0
        let captions = LastSameLetterPerformance.captions(for: today, allSessions: all)
        XCTAssertLessThanOrEqual(WorkCounter.loggedSetReads, sameDay * today.items.count)
        XCTAssertEqual(captions.count, today.items.count)
    }
#endif

#if DEBUG       // the counter it reads is in debug builds only
    func test_theFillInPass_ordersTheSessionsBeforeEachTargetOnce() throws {
        let (_, _, all) = try world()
        let ahead = all.filter { $0.status == .planned }
        XCTAssertGreaterThan(ahead.map(\.items.count).reduce(0, +), ahead.count, "several items a session")
        WorkCounter.orderingsBefore = 0
        _ = PlaceholderRefresh.plan(sessions: all, ctx: PlaceholderRefresh.Context(profile: nil, customExercises: [], policy: .shipped))
        XCTAssertEqual(WorkCounter.orderingsBefore, ahead.count)
    }
#endif

#if DEBUG       // the counter it reads is in debug builds only
    func test_carryForward_readsTheItemsForItsLiftsOnce() throws {
        let (ctx, today, _) = try world()
        for i in today.items { i.actualReps = [8, 8, 8]; i.actualLoads = [100, 100, 100]; i.actualRIRs = [2, 2, 2] }
        today.status = .completed
        try ctx.save()
        WorkCounter.liftIndexings = 0
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: today)
        XCTAssertEqual(WorkCounter.liftIndexings, 1)
    }
#endif

    /// Sessions dated ahead are in the index too: the projection and the count leave them out themselves.
    func test_oneLiftsSessions_giveWhatEverySessionGives() throws {
        let (ctx, _, all) = try world()
        for (n, s) in all.prefix(60).enumerated() {      // loads rise, so a session left out changes the answer
            for i in s.items { i.actualLoads = Array(repeating: Double(100 + 5 * n), count: 3); if n % 7 == 0 { i.actualReps = [8, 8, 3] } }
        }
        try ctx.save()
        let lifts = LoadProjectionService.LiftSessions(all)
        let active = LoadProjectionService.activeMesoSessionIDs(from: ctx)
        let now = Date()
        for lift in days.flatMap({ $0 }) {
            XCTAssertLessThan(lifts.holding(lift).count, all.count)
            func project(_ sessions: [Session]) -> String {
                String(describing: LoadProjectionService.project(exerciseId: lift, targetReps: 8, targetRIR: 2, repMin: 6, repMax: 10, currentWaveRaw: "a",
                                                                 allSessions: sessions, activeMesoSessionIDs: active, referenceDate: now))
            }
            XCTAssertEqual(project(lifts.holding(lift)), project(all), lift)
            XCTAssertEqual(LoadProjectionService.consecutiveCleanCount(exerciseId: lift, waveRaw: "a", repMin: 6, allSessions: lifts.holding(lift)),
                           LoadProjectionService.consecutiveCleanCount(exerciseId: lift, waveRaw: "a", repMin: 6, allSessions: all), lift)
        }
    }

    /// The prefetch changes how the items are loaded and nothing about what is fetched.
    func test_everySessionWithItems_asksForTheItems_andFetchesWhatThePlainFetchDoes() throws {
        let (ctx, _, _) = try world()
        let order = [SortDescriptor(\Session.date, order: .forward)]
        XCTAssertEqual(Session.everyWithItems(sortBy: order).relationshipKeyPathsForPrefetching, [\Session.items])
        let plain = try ctx.fetch(FetchDescriptor<Session>(sortBy: order))
        let with = try ctx.fetch(Session.everyWithItems(sortBy: order))
        XCTAssertEqual(with.map(\.persistentModelID), plain.map(\.persistentModelID))
        XCTAssertEqual(with.map(\.items.count), plain.map(\.items.count))
    }

#if DEBUG       // the counter it reads is in debug builds only
    /// The recap's "vs last time" looks at every session, so the day and the block come before the items.
    func test_theRecapsLastSession_readsOnlyTheSameDaysSessions() throws {
        let (_, today, all) = try world()
        let sameDay = all.filter { $0.dayLabel == today.dayLabel && $0.date < today.date }.count
        WorkCounter.loggedSetReads = 0
        XCTAssertNotNil(LastSameLetterPerformance.lastSession(for: today, allSessions: all))
        XCTAssertLessThanOrEqual(WorkCounter.loggedSetReads, sameDay * today.items.count)
    }
#endif

    // MARK: end of history-reading tests
}

// MARK: - Analytics list order

@MainActor
final class AnalyticsListOrderTests: XCTestCase {
    func test_exercisesTiedOnEntriesAndVolume_areListedByName() {
        func row(_ id: String, _ name: String, _ entries: Int = 5, _ volume: Int = 10) -> AnalyticsView.TopExerciseRow {
            .init(exerciseId: id, exerciseName: name, loggedEntries: entries, estimatedVolumeK: volume)
        }
        let rows = [row("e", "Row"), row("c", "Curl"), row("d", "Curl"), row("a", "Squat", 6, 1), row("b", "Bench", 5, 11)]
        for start in 0..<rows.count {
            let shuffled = Array(rows[start...] + rows[..<start])
            XCTAssertEqual(shuffled.sorted(by: AnalyticsView.listedBefore).map(\.exerciseId), ["a", "b", "c", "d", "e"])
        }
    }
}

// MARK: - History

/// History builds the rows near the screen, not one per workout ever done.
@MainActor
final class HistoryListTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!
    private var window: UIWindow?

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        sandbox.restore()
    }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    /// Weeks with a program order, a week of old data without one, a moved session, and a session outside any block.
    private func blocks(_ ctx: ModelContext) throws -> [Session] {
        let block = MesoBlock(name: "Synthetic", startDate: day(-60), status: .active)
        let other = MesoBlock(name: "Older", startDate: day(-200), status: .archived)
        ctx.insert(block); ctx.insert(other)
        for (b, offset) in [(block, -60), (other, -200)] {
            for n in 0..<12 {
                let week = n / 4 + 1
                let date = day(offset + (n == 5 ? 20 : n))        // one session moved past its neighbours
                let s = Session(date: date, status: .completed, weekIndex: week, dayLabel: "Day \(n % 4 + 1)", items: [])
                s.meso = b
                s.programIndex = week == 3 ? nil : 12 - n        // week 3 has no program order: by date
                ctx.insert(s)
                ctx.insert(SessionHistory(date: date, weekIndex: week, title: "Day", subtitle: "", totalExercises: 2, totalSets: 6, totalVolume: 4800, sessionId: s.id, exercises: []))
            }
        }
        ctx.insert(Session(date: day(-1), status: .completed, weekIndex: 1, dayLabel: "Loose", items: []))
        try ctx.save()
        return try ctx.fetch(FetchDescriptor<Session>())
    }

    func test_oneLookupOfDayNumbers_matchesEachSessionsOwn() throws {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let all = try blocks(c.mainContext)
        let positions = Session.positionsInWeek(all)
        XCTAssertEqual(all.map { positions[$0.persistentModelID] }, all.map(\.positionInWeek))
        XCTAssertEqual(positions.count, 24)
    }

    func test_historyRows_workOutNoWeekEach() async throws {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        _ = try blocks(c.mainContext)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for w in scene.windows where type(of: w) == UIWindow.self { w.rootViewController = UIViewController() }
        try await Task.sleep(nanoseconds: 500_000_000)
        Session.weekScans = 0
        RecomputeCounter.reset()
        let w = UIWindow(windowScene: scene)
        w.rootViewController = UIHostingController(rootView: HistoryView().injectLoadUnit().modelContainer(c))
        w.makeKeyAndVisible()
        window = w
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertGreaterThan(RecomputeCounter.counts(for: c)["history"] ?? 0, 0, "History read")
        XCTAssertEqual(Session.weekScans, 0)
    }

    func test_aLongHistory_buildsOnlyTheRowsNearTheScreen() async throws {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = c.mainContext
        for n in 0..<200 {
            ctx.insert(SessionHistory(date: day(-n), weekIndex: 1, title: "Day", subtitle: "", totalExercises: 2, totalSets: 6, totalVolume: 4800, sessionId: UUID(), exercises: []))
        }
        try ctx.save()
        RecomputeCounter.reset()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let w = UIWindow(windowScene: scene)
        w.rootViewController = UIHostingController(rootView: HistoryView().injectLoadUnit().modelContainer(c))
        w.makeKeyAndVisible()
        window = w
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let built = RecomputeCounter.counts(for: c)["historyRow"] ?? 0
        XCTAssertGreaterThan(built, 0, "the rows on screen")
        XCTAssertLessThan(built, 60, "of 200")
    }
}

// MARK: - Analytics

/// Analytics keeps what it computed, computes again when its inputs change, and shows what computing afresh gives.
@MainActor
final class AnalyticsCacheTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!
    private var window: UIWindow?

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        sandbox.restore()
    }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    private func store() throws -> ModelContainer {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = c.mainContext
        let block = MesoBlock(name: "Synthetic", startDate: day(-42), status: .active)
        ctx.insert(block)
        for n in 0..<40 {
            let items = ["bench_press", "barbell_curl", "lat_pulldown"].enumerated().map { order, id -> SessionItem in
                let i = SessionItem(order: order + 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, repMin: 6, repMax: 10)
                i.actualReps = [8, 8, 7]; i.actualLoads = [100 + Double(n), 100, 100]; i.actualRIRs = [2, 2, 1]; i.isCompleted = true
                return i
            }
            let s = Session(date: day(n - 40), status: n % 7 == 0 ? .planned : .completed, weekIndex: n / 7 + 1, dayLabel: "Day \(n % 4 + 1)", items: items)
            s.meso = block; s.programIndex = n + 1
            ctx.insert(s)
        }
        try ctx.save()
        return c
    }

    private func show(_ c: ModelContainer) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for w in scene.windows where type(of: w) == UIWindow.self { w.rootViewController = UIViewController() }
        let w = UIWindow(windowScene: scene)
        w.rootViewController = UIHostingController(rootView: AnalyticsView().injectLoadUnit().modelContainer(c))
        w.makeKeyAndVisible()
        window = w
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    func test_aNewAnalyticsScreen_onTheSameData_computesNothing() async throws {
        let c = try store()
        RecomputeCounter.reset()
        try await show(c)
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 1)
        window?.isHidden = true
        try await show(c)
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 1, "kept")

        let item = try XCTUnwrap(c.mainContext.fetch(FetchDescriptor<SessionItem>()).first)
        item.actualReps = [12, 12, 12]
        try c.mainContext.save()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 2, "the data changed")
    }

    /// The kept numbers follow their own store: a save anywhere else in the process leaves them, a save here or an announcement does not.
    func test_aSaveIntoAnotherStore_leavesTheKeptNumbers() throws {
        let c = try store()
        let other = try store()
        RecomputeCounter.reset()
        let cutoff = day(-42)      // once: it carries the time of day, and is part of what the numbers are kept by
        func show() { _ = AnalyticsView.current(in: c.mainContext, unit: .lb, mesoCutoff: cutoff) }
        show()
        try XCTUnwrap(other.mainContext.fetch(FetchDescriptor<SessionItem>()).first).actualReps = [1]
        try other.mainContext.save()
        show()
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 1, "another store's save")
        DataChanges.shared.announce()
        show()
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 2, "a change that is no save")
        try XCTUnwrap(c.mainContext.fetch(FetchDescriptor<SessionItem>()).first).actualReps = [2]
        try c.mainContext.save()
        show()
        XCTAssertEqual(RecomputeCounter.counts(for: c)["analytics"], 3, "this store's save")
    }

    func test_aSaveOrAnotherUnit_replacesTheKeptNumbers() throws {
        let c = try store()
        let cutoff = day(-42)
        func shown(_ unit: LoadUnit) -> [Int] { AnalyticsView.current(in: c.mainContext, unit: unit, mesoCutoff: cutoff).all.map(\.estimatedVolumeK) }
        let first = shown(.lb)
        XCTAssertNotEqual(shown(.kg), first, "another unit")
        XCTAssertEqual(shown(.lb), first)
        for i in try c.mainContext.fetch(FetchDescriptor<SessionItem>()) { i.actualLoads = [200, 200, 200] }
        try c.mainContext.save()
        XCTAssertNotEqual(shown(.lb), first, "the same unit, after a save")
    }

    /// What the screen is handed, after each kind of change, against computing from a context of its own with nothing kept.
    func test_theKeptNumbers_equalOnesComputedAfresh() async throws {
        let c = try store()
        let cutoff = day(-42)
        func kept(_ unit: LoadUnit) -> String {
            _ = ExerciseCatalog.all
            let key = AnalyticsCache.Key(generation: DataChanges.shared.generation(of: c), unit: unit, mesoCutoff: cutoff,
                                         day: Calendar.current.startOfDay(for: Date()), catalog: ExerciseCatalog.mergeCount)
            return text(AnalyticsCache.value(for: c, key: key) { AnalyticsView.compute(in: c.mainContext, unit: unit, mesoCutoff: cutoff) })
        }
        func afresh(_ unit: LoadUnit) -> String { text(AnalyticsView.compute(in: ModelContext(c), unit: unit, mesoCutoff: cutoff)) }
        func text(_ d: AnalyticsView.AnalyticsData) -> String {
            let rows = { (r: [AnalyticsView.TopExerciseRow]) in r.map { "\($0.exerciseId) \($0.loggedEntries) \($0.estimatedVolumeK)" }.joined(separator: ",") }
            let volume = d.volume.map { v in
                v.rows.map { "\($0.muscle) \($0.average) \($0.directAverage) \($0.status) \($0.series)" }.joined(separator: ";")
                    + " | " + v.weeks.map { "\($0.weekStart) \($0.sessionsText)" }.joined(separator: ";") + " | \(v.averagedWeeks) \(v.unmapped.map(\.id))"
            } ?? "-"
            return "\(d.total) \(d.completed) \(d.loggedEntries) \(d.completed7) \(d.completed30) [\(rows(d.top))] [\(rows(d.all))] \(volume)"
        }
        let first = kept(.lb)
        XCTAssertEqual(first, afresh(.lb))
        XCTAssertEqual(kept(.kg), afresh(.kg), "another unit")
        XCTAssertNotEqual(kept(.kg), first)

        for s in try c.mainContext.fetch(FetchDescriptor<Session>()) where s.weekIndex == 6 {
            for i in s.items { i.actualLoads = [200, 200, 200] }
        }
        try c.mainContext.save()
        XCTAssertEqual(kept(.lb), afresh(.lb), "after a save")
        XCTAssertNotEqual(kept(.lb), first)
    }
}
