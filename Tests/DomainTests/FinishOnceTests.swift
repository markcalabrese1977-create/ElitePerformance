import XCTest
import SwiftData
@testable import ElitePerformance

// MARK: - Volume regulation runs once per finished source (a re-save never moves the target's set count again)

@MainActor
final class VolumeRegulationOnceTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    /// A past session with a pain flag on `exerciseId` (the volume signal: one set fewer), today's session with the lift planned at 3 sets, and next
    /// week's session with it planned at `targetSets`. No block, same day name: the chain is the chronological next occurrence.
    private func make(_ exerciseId: String, load: Double, targetLoad: Double, targetSets: Int) throws -> (ModelContext, Session, SessionItem) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        func item(_ sets: Int, load: Double = load) -> SessionItem {
            let i = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: sets, targetRIR: 2, suggestedLoad: load)
            i.plannedRepsBySet = Array(repeating: 8, count: sets)
            i.plannedLoadsBySet = Array(repeating: load, count: sets)
            i.plannedRIRsBySet = Array(repeating: 2, count: sets)
            return i
        }
        let past = item(3)
        past.actualReps = [8, 8, 0]; past.actualLoads = [load, load, 0]; past.actualRIRs = [2, 2, RIREntry.unset]
        past.restPausePatternsBySet = ["", "", "SKIP"]; past.setFeedbackBySet = ["", "", SetFeedback.pain.rawValue]
        ctx.insert(Session(date: day(-7), status: .completed, weekIndex: 1, dayLabel: "Upper A", items: [past]))
        let today = Session(date: day(0), status: .planned, weekIndex: 2, dayLabel: "Upper A", items: [item(3)])
        ctx.insert(today)
        let target = item(targetSets, load: targetLoad)
        ctx.insert(Session(date: day(7), status: .planned, weekIndex: 3, dayLabel: "Upper A", items: [target]))
        try ctx.save()
        return (ctx, today, target)
    }

    /// Logs every planned set, finishes the way the app does, then edits the exercise note `edits` times. Returns the target's set count after the
    /// finish and after each edit.
    private func setCounts(_ exerciseId: String, load: Double, targetLoad: Double = 0, edits: Int = 4) throws -> [Int] {
        let (ctx, today, target) = try make(exerciseId, load: load, targetLoad: targetLoad, targetSets: 5)
        let vm = SessionScreenViewModel(session: today)
        let id = vm.exercises[0].id
        for n in 1...3 {
            if load > 0 { vm.updateActualLoad(exerciseID: id, setIndex: n, text: "\(Int(load))") }
            vm.updateActualReps(exerciseID: id, setIndex: n, text: "8")
            vm.updateActualRIR(exerciseID: id, setIndex: n, text: "2")
            vm.handleSetLogged(exerciseID: id, setIndex: n, context: ctx)
        }
        try FinishOnceSupport.finish(vm, ctx)
        XCTAssertEqual(today.status, .completed)
        var counts = [target.targetSets]
        for n in 1...edits {
            vm.setSessionNote(exerciseID: id, text: String(repeating: "x", count: n), context: ctx)
            counts.append(target.targetSets)
        }
        return counts
    }

    func test_loadedLift_emptyTarget_theSetCountMovesOnce() throws {
        XCTAssertEqual(try setCounts("bench_press", load: 100), [4, 4, 4, 4, 4], "control: 5 sets, one fewer for the pain flag; the seeded load then marks the target as written")
    }

    func test_loadedLift_plannedTarget_theSetCountNeverMoves() throws {
        XCTAssertEqual(try setCounts("bench_press", load: 100, targetLoad: 100), [5, 5, 5, 5, 5], "control: volume regulation only runs when a target is seeded")
    }

    func test_bodyweightLift_theSetCountMovesOnce_howeverOftenTheFinishedSessionIsSaved() throws {
        XCTAssertEqual(try setCounts("pull_up", load: 0), [4, 4, 4, 4, 4], "a bodyweight target has no load, so it must not read as unseeded on every re-save")
    }
}

enum FinishOnceSupport {
    /// Finish as the app does: the recap is built, then Done.
    @MainActor
    static func finish(_ vm: SessionScreenViewModel, _ ctx: ModelContext, recap: SessionRecap? = nil) throws {
        try vm.finish(using: ctx, recap: recap)
    }
}

// MARK: - A session is completed once, at Finish

@MainActor
final class FinishOnceTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private let cal = Calendar.current
    /// The moment the last set is logged: today at 18:00.
    private var workEnd: Date { cal.date(bySettingHour: 18, minute: 0, second: 0, of: Date())! }

    private func pin(_ now: Date) {
        SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now }
        addTeardownBlock { SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
    }

    private func item(_ id: String = "bench_press", load: Double, sets: Int = 3) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: sets, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 8)
        i.plannedRepsBySet = Array(repeating: 8, count: sets)
        i.plannedLoadsBySet = Array(repeating: load, count: sets)
        i.plannedRIRsBySet = Array(repeating: 2, count: sets)
        return i
    }

    /// Today's "Upper A" (planned this morning) with one lift planned at `load`, and next week's with the same lift planned at `targetLoad`.
    private func make(load: Double = 100, targetLoad: Double = 100) throws -> (ctx: ModelContext, today: Session, source: SessionItem, target: SessionItem, container: ModelContainer) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let morning = cal.date(bySettingHour: 5, minute: 0, second: 0, of: Date())!
        let source = item(load: load), target = item(load: targetLoad)
        let today = Session(date: morning, status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [source])
        ctx.insert(today)
        ctx.insert(Session(date: cal.date(byAdding: .day, value: 7, to: morning)!, status: .planned, weekIndex: 2, dayLabel: "Upper A", items: [target]))
        try ctx.save()
        pin(workEnd)
        return (ctx, today, source, target, c)
    }

    /// Logs every planned set at `load` x 8, RIR 2.
    private func logAll(_ vm: SessionScreenViewModel, _ ctx: ModelContext, load: Double) {
        for ex in vm.exercises {
            for set in ex.sets where ex.isPlannedRow(set) {
                vm.updateActualLoad(exerciseID: ex.id, setIndex: set.index, text: "\(Int(load))")
                vm.updateActualReps(exerciseID: ex.id, setIndex: set.index, text: "8")
                vm.updateActualRIR(exerciseID: ex.id, setIndex: set.index, text: "2")
                vm.handleSetLogged(exerciseID: ex.id, setIndex: set.index, context: ctx)
            }
        }
    }

    private func histories(_ container: ModelContainer, for s: Session) throws -> [SessionHistory] {
        let id = s.id
        return try ModelContext(container).fetch(FetchDescriptor<SessionHistory>()).filter { $0.sessionId == id }
    }

    /// What a fresh context reads from the store: the saved status.
    private func savedStatus(_ container: ModelContainer, of s: Session) throws -> SessionStatus? {
        let id = s.id
        return try ModelContext(container).fetch(FetchDescriptor<Session>()).first { $0.id == id }?.status
    }

    private func launch(_ container: ModelContainer, at now: Date) {
        pin(now)
        let ctx = ModelContext(container)
        for b in StartupBackfills.registered { b.run(ctx) }
    }

    private func exported(_ ctx: ModelContext, _ s: Session) throws -> Data {
        let root = try BackupTestSupport.exportJSON(ctx)
        let sessions = try XCTUnwrap(root["sessions"] as? [[String: Any]])
        let mine = try XCTUnwrap(sessions.first { ($0["id"] as? String) == s.id?.uuidString })
        return try JSONSerialization.data(withJSONObject: mine, options: [.sortedKeys])
    }

    // I1

    func test_theLastSet_doesNotComplete_finishDoes_withItsHistoryRowInTheSameSave() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        XCTAssertTrue(vm.isSessionComplete, "every planned row is done")
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress, "every set logged is not Finish")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
        XCTAssertEqual(f.target.suggestedLoad, 100, "nothing is carried forward before Finish")
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .completed)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
        XCTAssertGreaterThan(f.target.suggestedLoad, 100, "the first carry-forward pass ran inside Finish")
    }

    // I3

    func test_finishTappedLater_dateAndCompletedAtAreTheLastSet_notTheTap() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        pin(workEnd.addingTimeInterval(30 * 60))
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.today.completedAt, workEnd)
        XCTAssertEqual(f.today.date, workEnd)
        XCTAssertEqual(f.today.appDuration, f.today.startedAt.map { workEnd.timeIntervalSince($0) })
    }

    // I2

    func test_reducedToggledAfterTheLastSet_thenFinish_nextWeeksPlanHolds() throws {
        let control = try make()
        let cvm = SessionScreenViewModel(session: control.today)
        logAll(cvm, control.ctx, load: 100)
        try FinishOnceSupport.finish(cvm, control.ctx)
        XCTAssertGreaterThan(control.target.suggestedLoad, 100, "control: the same session, not reduced, earns an increase")

        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        vm.setReduced(true, using: f.ctx)                       // the Finish step's offer, after the last set
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.target.suggestedLoad, 100, "reduced: the plan holds")
        XCTAssertEqual(f.target.plannedLoadsBySet, [100, 100, 100])
        XCTAssertNil(f.target.coachNote)
    }

    func test_overrideReasonChosenInTheRecap_reachesCarryForward() throws {
        // Next week holds a stale 110; the lifter went lighter (80) on a 100 plan.
        let control = try make(load: 100, targetLoad: 110)
        let cvm = SessionScreenViewModel(session: control.today)
        logAll(cvm, control.ctx, load: 80)
        try FinishOnceSupport.finish(cvm, control.ctx)
        XCTAssertNotEqual(control.target.suggestedLoad, 110, "control: with no reason, the lighter session is written onto next week")

        let f = try make(load: 100, targetLoad: 110)
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 80)
        let recap = vm.buildRecap(using: f.ctx)                 // the recap is on screen
        f.source.loadOverrideReason = .jointTenderness          // LoadOverridePromptRow's write
        try FinishOnceSupport.finish(vm, f.ctx, recap: recap)   // Done
        XCTAssertEqual(f.target.suggestedLoad, 110, "a suppressing reason: nothing is written onto next week")
        XCTAssertEqual(f.target.plannedLoadsBySet, [110, 110, 110])
    }

    // I5

    func test_finishTappedTwice_writesNoBaseline_andLeavesTheCompletedItemByteIdentical() throws {
        let f = try make(load: 0, targetLoad: 0)                // a zero-plan lift: the first finish adopts what was lifted
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.source.suggestedLoad, 100, "the first finish adopts the lifted load as the baseline")
        // The same finished item with a zero plan again (as a swap on a completed session leaves it): a second Finish must not adopt.
        f.source.suggestedLoad = 0; f.source.plannedLoadsBySet = [0, 0, 0]; try f.ctx.save()
        let reopened = SessionScreenViewModel(session: f.today)
        reopened.persist(using: f.ctx)                           // the settling save every reopened session gets
        let before = try exported(f.ctx, f.today)
        try FinishOnceSupport.finish(reopened, f.ctx)
        XCTAssertEqual(f.source.suggestedLoad, 0, "no baseline write")
        XCTAssertEqual(try exported(f.ctx, f.today), before, "the completed session is byte-identical")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1, "and it still has one history row")
    }

    func test_addSetOnAFinishedSession_thenFinishAgain_neverAdoptsABaseline() throws {
        let f = try make(load: 0, targetLoad: 0)
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        try FinishOnceSupport.finish(vm, f.ctx)
        f.source.suggestedLoad = 0; f.source.plannedLoadsBySet = [0, 0, 0]; try f.ctx.save()
        let reopened = SessionScreenViewModel(session: f.today)
        reopened.addSet(toExerciseID: reopened.exercises[0].id, context: f.ctx)
        XCTAssertEqual(f.today.status, .inProgress, "a new unlogged set: the session is open again")
        logAll(reopened, f.ctx, load: 100)
        try FinishOnceSupport.finish(reopened, f.ctx)
        XCTAssertEqual(f.today.status, .completed)
        XCTAssertEqual(f.source.suggestedLoad, 0, "finishing again never adopts a baseline")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
    }

    // I4

    func test_allSetsLogged_appClosed_launchNextDay_isFinished_withItsHistoryRow_datedTheDayOfTheWork() throws {
        let f = try make()
        logAll(SessionScreenViewModel(session: f.today), f.ctx, load: 100)       // ...and the app is closed without Finish
        launch(f.container, at: cal.date(byAdding: .day, value: 1, to: cal.date(bySettingHour: 7, minute: 0, second: 0, of: Date())!)!)
        let ctx = ModelContext(f.container)
        let id = f.today.id
        let s = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.id == id })
        XCTAssertEqual(s.status, .completed)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
        XCTAssertEqual(s.date, workEnd, "the day (and time) of the work, not of the launch")
        XCTAssertEqual(s.completedAt, workEnd)
        XCTAssertEqual(try histories(f.container, for: f.today).first?.date, workEnd)
        let targetLoad = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.weekIndex == 2 }?.items.first?.suggestedLoad)
        XCTAssertGreaterThan(targetLoad, 100, "finished through the same finish(): carry-forward ran")
    }

    func test_allSetsLogged_appClosed_launchTheSameDay_isStillInProgress() throws {
        let f = try make()
        logAll(SessionScreenViewModel(session: f.today), f.ctx, load: 100)
        launch(f.container, at: workEnd.addingTimeInterval(3 * 3600))            // 21:00 the same day
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
    }

    func test_launchNextDay_leavesASessionWithAnUnloggedPlannedRowAlone() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        let ex = vm.exercises[0]
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 1, text: "100"); vm.updateActualReps(exerciseID: ex.id, setIndex: 1, text: "8")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: f.ctx)
        launch(f.container, at: workEnd.addingTimeInterval(24 * 3600))
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress, "one of three sets logged: not auto-finished")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
    }
}
