import XCTest
import SwiftData
@testable import ElitePerformance

/// A block of "Upper A" sessions a week apart, one lift each, on a pinned clock (Fri Dec 18, 2026, 18:00).
@MainActor
class SkipSessionTestCase: XCTestCase {
    var keep: [ModelContainer] = []
    let cal = Calendar.current

    func at(_ m: Int, _ d: Int, _ h: Int = 0) -> Date { cal.date(from: DateComponents(year: 2026, month: m, day: d, hour: h))! }

    func pin(_ now: Date) {
        SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now }
        addTeardownBlock { SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
    }

    func context() throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return ModelContext(c)
    }

    func item(_ load: Double = 100, id: String = "bench_press", wave: String? = nil) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 8)
        i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [load, load, load]; i.plannedRIRsBySet = [2, 2, 2]
        i.waveRaw = wave
        return i
    }

    @discardableResult
    func session(_ ctx: ModelContext, _ block: MesoBlock, _ date: Date, week: Int = 1, label: String = "Upper A", _ item: SessionItem, status: SessionStatus = .planned) -> Session {
        let s = Session(date: date, status: status, weekIndex: week, dayLabel: label, items: [item])
        s.meso = block; ctx.insert(s)
        return s
    }

    func block(_ ctx: ModelContext, start: Date? = nil) -> MesoBlock {
        let b = MesoBlock(name: "B", startDate: start ?? at(12, 11), status: .active, totalWeeks: 4)
        ctx.insert(b)
        return b
    }

    /// Marks `item` as three logged sets, or as three skipped ones.
    func done(_ item: SessionItem, reps: Int?, load: Double = 100, rir: Int = 2) {
        item.isCompleted = true
        if let reps {
            item.actualReps = [reps, reps, reps]; item.actualLoads = [load, load, load]; item.actualRIRs = [rir, rir, rir]
        } else {
            item.actualReps = [0, 0, 0]; item.actualLoads = [0, 0, 0]; item.actualRIRs = RIREntry.unsetArray(count: 3)
            item.restPausePatternsBySet = ["SKIP", "SKIP", "SKIP"]; item.setFeedbackBySet = ["", "", ""]
        }
    }

    func history(_ ctx: ModelContext) throws -> Int { try ctx.fetchCount(FetchDescriptor<SessionHistory>()) }
}

// MARK: - Finishing a session with nothing logged skips it

@MainActor
final class FinishWithNothingLoggedTests: SkipSessionTestCase {

    private func make() throws -> (ctx: ModelContext, today: Session, next: Session) {
        let ctx = try context(), b = block(ctx)
        let today = session(ctx, b, at(12, 18, 5), item())
        let next = session(ctx, b, at(12, 25, 5), week: 2, item(0))        // an empty plan: carry-forward would fill it
        try ctx.save()
        pin(at(12, 18, 18))
        return (ctx, today, next)
    }

    private func skipAll(_ vm: SessionScreenViewModel, _ ctx: ModelContext, reasons: [SetFeedback] = [.none, .none, .none]) {
        for (n, r) in reasons.enumerated() { vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: n + 1, reason: r, context: ctx) }
    }

    func test_everySetSkipped_finishSkipsTheSession_andWritesNothingElse() throws {
        let (ctx, today, next) = try make()
        let vm = SessionScreenViewModel(session: today)
        skipAll(vm, ctx)
        XCTAssertEqual(today.date, at(12, 18, 18), "control: the last row stamped the work's end on the date")
        XCTAssertTrue(vm.finishWouldSkip(using: ctx), "the screen asks")
        try vm.finish(using: ctx)

        XCTAssertEqual(today.status, .planned)
        XCTAssertEqual(today.skippedAt, at(12, 18, 18))
        XCTAssertEqual(today.date, at(12, 18, 5), "back on its planned date")
        XCTAssertNil(today.completedAt)
        XCTAssertNil(today.hkWorkoutUUID)
        XCTAssertEqual(try history(ctx), 0, "no History row")
        XCTAssertEqual(next.items[0].suggestedLoad, 0, "no carry-forward")
        XCTAssertNil(next.items[0].coachNote)
        XCTAssertNil(today.items[0].coachNote, "the 0 of 3 line goes with the marks")
        XCTAssertFalse(SessionEditSafety.hasLoggedData(today), "the rows are unlogged again, as after Skip")
        XCTAssertFalse(vm.isSessionComplete, "and so are the screen's")
    }

    func test_aPainReasonIsKept_andHoldsTheNextLoad() throws {
        let ctx = try context(), b = block(ctx)
        let first = session(ctx, b, at(12, 11, 5), item(100), status: .completed)
        done(first.items[0], reps: 8)
        let today = session(ctx, b, at(12, 18, 5), week: 2, item(100))
        let next = session(ctx, b, at(12, 25, 5), week: 3, item(80))
        try ctx.save()
        pin(at(12, 18, 18))
        let vm = SessionScreenViewModel(session: today)
        skipAll(vm, ctx, reasons: [.pain, .fatigue, .none])
        try vm.finish(using: ctx)

        XCTAssertNotNil(today.skippedAt)
        XCTAssertEqual(today.items[0].setFeedbackBySet.prefix(3), ["pain", "", ""])
        XCTAssertEqual(today.items[0].restPausePatternsBySet.prefix(3), ["SKIP", "", ""])
        pin(at(12, 19, 8))
        let all = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))
        func changes() -> Int { PlaceholderRefresh.plan(sessions: all, ctx: .init(profile: nil, customExercises: []), now: at(12, 19, 8)).filter { $0.item === next.items[0] }.count }
        XCTAssertEqual(changes(), 0, "pain holds the next load")
        today.items[0].setFeedbackBySet = ["", "", ""]
        XCTAssertGreaterThan(changes(), 0, "control: without the reason the refresh would write it")
    }

    func test_leftOpen_theNextDaysLaunchSkipsItWithoutAsking() throws {
        let (ctx, today, next) = try make()
        skipAll(SessionScreenViewModel(session: today), ctx)
        pin(at(12, 19, 8))
        XCTAssertEqual(UnfinishedSessionAutoFinish.run(in: ctx, now: at(12, 19, 8)), 0, "none was finished")
        XCTAssertEqual(today.status, .planned)
        XCTAssertNotNil(today.skippedAt)
        XCTAssertEqual(today.date, at(12, 18, 5))
        XCTAssertEqual(try history(ctx), 0)
        XCTAssertEqual(next.items[0].suggestedLoad, 0)
    }

    func test_oneLoggedSet_isFinishedAsBefore() throws {
        let (ctx, today, _) = try make()
        let vm = SessionScreenViewModel(session: today), id = vm.exercises[0].id
        vm.updateActualLoad(exerciseID: id, setIndex: 1, text: "100")
        vm.updateActualReps(exerciseID: id, setIndex: 1, text: "8")
        vm.handleSetLogged(exerciseID: id, setIndex: 1, context: ctx)
        for n in 2...3 { vm.skipSet(exerciseID: id, setIndex: n, context: ctx) }
        XCTAssertFalse(vm.finishWouldSkip(using: ctx))
        try vm.finish(using: ctx)
        XCTAssertEqual(today.status, .completed)
        XCTAssertNil(today.skippedAt)
        XCTAssertEqual(try history(ctx), 1)
    }

    /// Logged, then changed to a skip: nothing is logged any more, and the start stamp goes with it.
    func test_aLoggedSetTurnedIntoASkip_countsAsNothingLogged() throws {
        let (ctx, today, _) = try make()
        let vm = SessionScreenViewModel(session: today), id = vm.exercises[0].id
        vm.updateActualLoad(exerciseID: id, setIndex: 1, text: "100")
        vm.updateActualReps(exerciseID: id, setIndex: 1, text: "8")
        vm.handleSetLogged(exerciseID: id, setIndex: 1, context: ctx)
        XCTAssertNotNil(today.startedAt)
        skipAll(vm, ctx)
        try vm.finish(using: ctx)
        XCTAssertNotNil(today.skippedAt)
        XCTAssertNil(today.startedAt)
    }

    /// A session finished before has a History row, and an added set opens it again: finishing it again completes it, whatever was changed
    /// (a skip would leave that row behind).
    func test_aSessionFinishedBefore_isNotTurnedIntoASkip() throws {
        let (ctx, today, _) = try make()
        let vm = SessionScreenViewModel(session: today), id = vm.exercises[0].id
        for n in 1...3 {
            vm.updateActualLoad(exerciseID: id, setIndex: n, text: "100")
            vm.updateActualReps(exerciseID: id, setIndex: n, text: "8")
            vm.handleSetLogged(exerciseID: id, setIndex: n, context: ctx)
        }
        try vm.finish(using: ctx)
        vm.addSet(toExerciseID: id, context: ctx)
        XCTAssertEqual(today.status, .inProgress, "control: the added set opened it again")
        skipAll(vm, ctx, reasons: [.none, .none, .none, .none])
        XCTAssertTrue(vm.isSessionComplete)
        XCTAssertFalse(today.hasLoggedSet, "control: nothing is logged any more")
        XCTAssertFalse(vm.finishWouldSkip(using: ctx))
        try vm.finish(using: ctx)
        XCTAssertEqual(today.status, .completed)
        XCTAssertEqual(try history(ctx), 1)
    }
}
