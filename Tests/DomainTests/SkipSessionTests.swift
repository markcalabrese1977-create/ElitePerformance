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
    /// A skipped session has no History row, so no Skip confirmation may say it stays there; every one uses the same text.
    func test_theConfirmation_saysWhatSkippingDoes_onEveryScreen() throws {
        XCTAssertEqual(NothingLoggedText.message, "It's marked as skipped, and the rest of your plan doesn't change. Skipped sessions aren't listed in History.")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Features/Home/ProgramPlanView.swift", "Features/MainTab/MainTabView.swift", "Features/Session/SessionView.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            XCTAssertFalse(text.contains("stays in your history"), file)
            XCTAssertTrue(text.contains("Text(NothingLoggedText.message)"), file)
        }
    }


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
        let next = session(ctx, b, at(12, 25, 5), week: 3, item(0))          // empty, so the refresh has something to write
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

// MARK: - Counted and compared: completed with at least one logged set

/// "Upper A" done Dec 4, completed with every set skipped on Dec 11, and today's on Dec 18, in one block. Every test here reads the Dec 11
/// session through a different screen or check, and expects it not to count.
@MainActor
final class PerformedSessionTests: SkipSessionTestCase {
    private struct Fixture { let ctx: ModelContext, block: MesoBlock, done: Session, empty: Session, today: Session }

    private func make(wave: String? = nil) throws -> Fixture {
        let ctx = try context(), b = block(ctx, start: at(12, 4))
        let done = session(ctx, b, at(12, 4, 18), item(100, wave: wave), status: .completed)
        self.done(done.items[0], reps: 8)
        let empty = session(ctx, b, at(12, 11, 18), week: 2, item(100, wave: wave), status: .completed)
        self.done(empty.items[0], reps: nil)
        let today = session(ctx, b, at(12, 18, 5), week: 3, item(100, wave: wave))
        self.done(today.items[0], reps: 7)
        try ctx.save()
        return Fixture(ctx: ctx, block: b, done: done, empty: empty, today: today)
    }
    private func all(_ f: Fixture) throws -> [Session] { try f.ctx.fetch(FetchDescriptor<Session>()) }
    private func snapshot(_ f: Fixture) throws -> AnalyticsSnapshot { SetRecordBuilder.build(sessions: try all(f)) }

    func test_theTest_isCompletedWithALoggedSet() throws {
        let f = try make()
        XCTAssertTrue(f.done.isPerformed)
        XCTAssertFalse(f.empty.isPerformed)
        XCTAssertFalse(f.today.isPerformed, "logged, not completed")
        let records = try snapshot(f).sessions.sorted { $0.date < $1.date }
        XCTAssertEqual(records.map(\.isPerformed), [true, false, false], "the analytics record gives the same answer")
    }

    func test_vsLastTime_comparesWithTheLastPerformedSession() throws {
        let f = try make(wave: "a")
        let sessions = try all(f)
        let c = SessionRecapComparison.make(for: f.today, allSessions: sessions)
        XCTAssertEqual(c?.matchedLastReps, 24, "Dec 4: three sets of 8; the Dec 11 session has nothing to compare with")
        XCTAssertNil(SessionRecapComparison.make(for: f.empty, allSessions: sessions), "and shows no comparison of its own")
        XCTAssertTrue(LastSameLetterPerformance.lastExposure(for: f.today.items[0], in: f.today, allSessions: sessions)?.session === f.done, "Last A")
    }

    func test_mesoSummary_countsPerformedSessions_theOtherStaysDue() throws {
        let f = try make()
        XCTAssertEqual(MesoHeader.of(f.block, now: at(12, 18, 18)).sessionsText, "1/3 sessions")
        XCTAssertEqual(MesoPerformanceAnalyzer.analyze(meso: f.block, allPriorSessions: [], bodyWeight: nil)?.completedSessions, 1)
        let week = MuscleVolume.weekly(in: try snapshot(f), asOf: at(12, 18, 18))
        XCTAssertEqual(week.map(\.completedSessions).reduce(0, +), 1)
        XCTAssertEqual(AnalyticsView.performedCount(try all(f), since: at(12, 1)), 1, "Analytics: Completed")
    }

    func test_aBlockCompletedWithNothingLogged_isNoBlockToCompareWith() throws {
        let f = try make()
        let other = MesoBlock(name: "Later", startDate: at(12, 12), status: .archived, totalWeeks: 1)
        f.ctx.insert(other)
        let s = session(f.ctx, other, at(12, 12, 18), item(100), status: .completed)
        done(s.items[0], reps: nil)
        try f.ctx.save()
        XCTAssertEqual(MuscleVolume.currentMesoKey(in: try snapshot(f)), LastBlockComparison.key(for: f.block))
    }

    /// Misses count only while the block goes on, which a session done later shows. One with nothing logged does not show it, and is a miss itself.
    func test_fatigueCheck_anEmptySessionIsNotWorkDone() throws {
        let ctx = try context(), b = block(ctx, start: at(12, 1))
        let first = session(ctx, b, at(12, 1, 18), item(), status: .completed); done(first.items[0], reps: 8)
        for d in [3, 5] { session(ctx, b, at(12, d, 5), label: "Day \(d)", item()) }
        let empty = session(ctx, b, at(12, 9, 18), label: "Day 9", item(), status: .completed); done(empty.items[0], reps: nil)
        for s in b.sessions { s.plannedDateExact = true }
        try ctx.save()
        var policy = FatiguePolicy.default
        policy.missedSessionCount = 2
        func missed() throws -> [FatigueSignal] {
            FatigueMonitor.signals(in: SetRecordBuilder.build(sessions: try ctx.fetch(FetchDescriptor<Session>())), policy: policy, loadIncrementLb: 5, asOf: at(12, 18)).filter { $0.type == .missedSessions }
        }
        XCTAssertEqual(try missed().count, 0, "nothing was done after Dec 1: the block was dropped, not missed")
        let later = session(ctx, b, at(12, 11, 18), label: "Day 11", item(), status: .completed); done(later.items[0], reps: 8)
        later.plannedDateExact = true
        try ctx.save()
        XCTAssertEqual(try missed().last?.evidence.hasPrefix("3 sessions not done"), true, "Dec 3, Dec 5 and the empty Dec 9")
    }

    func test_aDeloadWithNothingLogged_doesNotResetTheFatigueWindow() throws {
        let ctx = try context(), b = block(ctx)
        let deload = session(ctx, b, at(12, 11, 18), item(wave: "deload"), status: .completed); done(deload.items[0], reps: nil)
        try ctx.save()
        let snap = SetRecordBuilder.build(sessions: try ctx.fetch(FetchDescriptor<Session>()))
        XCTAssertTrue(snap.sessions[0].isDeloadWeek, "control")
        let signals = [FatigueSignal(type: .selfReport, date: at(12, 10), exerciseId: nil, exerciseName: nil, evidence: "x")]
        XCTAssertEqual(FatigueMonitor.assess(signals: signals, snapshot: snap, asOf: at(12, 12)).signals.count, 1)
    }

    /// Two performed sessions with every set rated 0; the empty one after them hides neither.
    func test_everySetRated0_looksAtTheLastTwoPerformedSessions() throws {
        let f = try make()
        done(f.done.items[0], reps: 8, rir: 0)
        done(f.today.items[0], reps: 8, rir: 0)
        XCTAssertTrue(CoachingEngine.lifterRatingsUninformative(asOf: f.today, allSessions: try all(f), policy: .shipped))
        done(f.done.items[0], reps: 8, rir: 1)
        XCTAssertFalse(CoachingEngine.lifterRatingsUninformative(asOf: f.today, allSessions: try all(f), policy: .shipped), "control: one other rating clears it")
    }

    func test_aMissedSession_isHiddenOnlyByAPerformedOne() throws {
        let ctx = try context(), b = block(ctx)
        let missed = session(ctx, b, at(12, 16, 5), item())
        let empty = session(ctx, b, at(12, 17, 18), item(), status: .completed); done(empty.items[0], reps: nil)
        try ctx.save()
        func overdue() -> [Session] { SessionItemEditService.overdueSessions(in: [missed, empty], now: at(12, 18, 8)) }
        XCTAssertEqual(overdue().count, 1, "nothing replaced it")
        done(empty.items[0], reps: 8); empty.items[0].restPausePatternsBySet = ["", "", ""]
        XCTAssertEqual(overdue().count, 0, "control: the same day trained later replaces it")
    }

    func test_restoreSummary_lastCompletedSession_inTheStoreAndInAFile() throws {
        let f = try make()
        let store = try BackupContentSummary.of(store: f.ctx)
        XCTAssertEqual(store.lastCompletedDate, f.done.date)
        XCTAssertEqual(store.lastCompletedSessionId, f.done.id)
        XCTAssertEqual(store.completedSessions, 2, "the data-loss check keeps counting what is stored")
        let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: f.ctx).url
        let file = try BackupContentSummary.of(file: url)
        XCTAssertEqual(file.lastCompletedDate, f.done.date)
        XCTAssertEqual(file.lastCompletedSessionId, f.done.id)
        XCTAssertEqual(file.completedSessions, 2)
    }

    func test_healthCard_onlyForAPerformedSession() throws {
        let f = try make()
        XCTAssertTrue(WorkoutMetricsVisibility.shows(for: f.done))
        XCTAssertFalse(WorkoutMetricsVisibility.shows(for: f.empty))
    }
}

// MARK: - "Skip session" for today's session

/// Upper A was due yesterday (Dec 17), Push A is today (Dec 18), Pull A tomorrow and Legs A next week.
@MainActor
final class SkipTodayTests: SkipSessionTestCase {
    private struct Fixture { let ctx: ModelContext, block: MesoBlock, missed: Session, today: Session, tomorrow: Session, later: Session }

    private func make() throws -> Fixture {
        let ctx = try context(), b = block(ctx)
        let f = Fixture(ctx: ctx, block: b,
                        missed: session(ctx, b, at(12, 17, 5), item()),
                        today: session(ctx, b, at(12, 18, 5), label: "Push A", item(id: "overhead_press")),
                        tomorrow: session(ctx, b, at(12, 19, 5), label: "Pull A", item(id: "barbell_row")),
                        later: session(ctx, b, at(12, 23, 5), week: 2, label: "Legs A", item(id: "back_squat")))
        try ctx.save()
        pin(at(12, 18, 8))
        return f
    }
    private var now: Date { at(12, 18, 8) }
    private func skip(_ f: Fixture) throws { try SessionItemEditService.skipUnlogged(f.today, now: now, in: f.ctx) }

    func test_offeredOnlyWhileNothingIsLogged() throws {
        let f = try make()
        XCTAssertTrue(TodaySessions.canSkip(f.today))
        let vm = SessionScreenViewModel(session: f.today), id = vm.exercises[0].id
        vm.skipSet(exerciseID: id, setIndex: 1, context: f.ctx)
        XCTAssertTrue(TodaySessions.canSkip(f.today), "a skipped set is not a logged one")
        vm.updateActualLoad(exerciseID: id, setIndex: 2, text: "100")
        vm.updateActualReps(exerciseID: id, setIndex: 2, text: "8")
        vm.handleSetLogged(exerciseID: id, setIndex: 2, context: f.ctx)
        XCTAssertFalse(TodaySessions.canSkip(f.today))
        try skip(f)
        XCTAssertNil(f.today.skippedAt, "and the skip itself refuses")
    }

    func test_skip_leavesTheSessionOnItsDay_andTodayMovesOn() throws {
        let f = try make()
        f.today.plannedDate = at(12, 16, 5)          // a date that differs from the day it is on: nothing stamped it, so it stays
        try skip(f)
        XCTAssertEqual(f.today.skippedAt, now)
        XCTAssertEqual(f.today.status, .planned)
        XCTAssertEqual(f.today.date, at(12, 18, 5))
        XCTAssertFalse(TodaySessions.canSkip(f.today))
        XCTAssertNil(TodaySessions.today(f.block.sessions, now: now))
        XCTAssertTrue(TodaySessions.next(f.block.sessions, now: now) === f.tomorrow)
        XCTAssertFalse(ProgramListSessions.activeBlockFuture(f.block.sessions, now: now).contains { $0 === f.today }, "off the Program tab's list too")
    }

    func test_sessionsLeft_andTheCurrentWeek_leaveItOut_dueKeepsIt() throws {
        let f = try make()
        XCTAssertEqual(MesoRemaining.of(f.block, now: now).remainingSessions, 3, "control")
        try skip(f)
        XCTAssertEqual(MesoRemaining.of(f.block, now: now).remainingSessions, 2)
        XCTAssertEqual(MesoHeader.of(f.block, now: now).sessionsText, "0/2 sessions", "yesterday's and today's were due")
        f.tomorrow.skippedAt = now
        XCTAssertEqual(MesoHeader.of(f.block, now: now).currentWeek, 2, "the next session to do is in week 2")
    }

    func test_doToday_usesTheDay_andLeavesTheSkippedSessionWhereItIs() throws {
        let f = try make()
        XCTAssertEqual(SessionItemEditService.planPlaceOverdue(f.missed, on: now, context: f.ctx, now: now).moves.count, 3, "control: it would push today's and tomorrow's")
        try skip(f)
        let plan = SessionItemEditService.planPlaceOverdue(f.missed, on: now, context: f.ctx, now: now)
        XCTAssertNil(plan.refusal)
        XCTAssertEqual(plan.moves.count, 1, "the day is free")
        try SessionItemEditService.applySlide(plan, in: f.ctx)
        XCTAssertEqual(f.missed.date, at(12, 18, 5))
        XCTAssertEqual(f.today.date, at(12, 18, 5), "the skipped session keeps its day")
        XCTAssertEqual(f.tomorrow.date, at(12, 19, 5))
        XCTAssertTrue(TodaySessions.today(f.block.sessions, now: now) === f.missed)
    }

    func test_restToday_movesTheSessionToDo_notTheSkippedOne() throws {
        let f = try make()
        f.missed.date = at(12, 18, 6); f.missed.plannedDate = at(12, 18, 6)       // a second session today, later than Push A
        try skip(f)
        XCTAssertTrue(SessionItemEditService.planRestToday(meso: f.block, context: f.ctx, now: now).session === f.missed)
    }

    /// Skipped for pain, the session keeps the mark; it still must not hold up the next block.
    func test_startNextBlock_doesNotCountIt_norRemoveIt() throws {
        let f = try make()
        for s in [f.missed, f.tomorrow, f.later] { f.ctx.delete(s) }
        let vm = SessionScreenViewModel(session: f.today)
        vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 1, reason: .pain, context: f.ctx)
        XCTAssertEqual(SessionItemEditService.remainingSessions(of: f.block, now: now).count, 1, "control")
        try skip(f)
        XCTAssertTrue(SessionEditSafety.hasLoggedData(f.today), "control: the pain mark is kept")
        XCTAssertEqual(SessionItemEditService.remainingSessions(of: f.block, now: now).count, 0)
        for s in f.block.sessions { s.items.forEach { $0.setFeedbackBySet = ["", "", ""]; $0.restPausePatternsBySet = ["", "", ""] } }
        let plan = SessionItemEditService.planNextMeso(meso: f.block, name: "Next", startDate: at(12, 21), endOldMesoNow: true, context: f.ctx, now: now)
        XCTAssertTrue(plan.sessionsToDelete.isEmpty, "a skipped session is history")
    }
}

// MARK: - The base follows the back-off rows, never one of them

@MainActor
final class BaseFollowsTheRowsTests: SkipSessionTestCase {
    private func stored(_ item: SessionItem) throws -> (ModelContext, Session) {
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), item)
        try ctx.save(); pin(at(12, 18, 18))
        return (ctx, s)
    }
    private func save(_ ctx: ModelContext, _ s: Session) { SessionScreenViewModel(session: s).persist(using: ctx) }
    private func base(_ i: SessionItem) -> [Double] { [Double(i.targetReps), Double(i.targetRIR), i.suggestedLoad] }

    func test_aOneOffOnSetOne_leavesTheBase() throws {
        let i = item()
        i.plannedRepsBySet = [11, 8, 8]; i.plannedRIRsBySet = [3, 2, 2]; i.plannedLoadsBySet = [110, 100, 100]
        let (ctx, s) = try stored(i)
        save(ctx, s)
        XCTAssertEqual(base(i), [8, 2, 100])
    }

    func test_aSave_givesTheBaseWhatEveryBackOffRowHolds_eachFieldOnItsOwn() throws {
        let i = item()
        i.plannedRepsBySet = [10, 10, 10]; i.plannedRIRsBySet = [1, 1, 1]; i.plannedLoadsBySet = [120, 120, 125]
        let (ctx, s) = try stored(i)
        save(ctx, s)
        XCTAssertEqual(base(i), [10, 1, 100], "reps and RIR agree; the loads do not")
    }

    func test_topRows_doNotCount() throws {
        let i = item()
        i.plannedRepsBySet = [10, 10, 10, 5]; i.plannedRIRsBySet = [1, 1, 1, 0]; i.plannedLoadsBySet = [120, 120, 120, 150]
        i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        let (ctx, s) = try stored(i)
        save(ctx, s)
        XCTAssertEqual(base(i), [10, 1, 120])
    }

    /// One editor at a time: each syncs every field, so two used together would cover for each other.
    private func assertMovesTheBaseOnTheLastRow(_ edit: (SessionItem, Int) -> Void, to want: [Double], file: StaticString = #filePath, line: UInt = #line) throws {
        let i = item()
        _ = try stored(i)
        for k in 0..<3 {
            XCTAssertEqual(base(i), [8, 2, 100], "after \(k) rows", file: file, line: line)
            edit(i, k)
        }
        XCTAssertEqual(base(i), want, file: file, line: line)
    }

    func test_theRepsEditor_movesTheBaseOnceEveryBackOffRowAgrees() throws {
        try assertMovesTheBaseOnTheLastRow({ PlanStepperEdits.setPlannedReps($0, at: $1, to: 10) }, to: [10, 2, 100])
    }

    func test_theRIREditor_movesTheBaseOnceEveryBackOffRowAgrees() throws {
        try assertMovesTheBaseOnTheLastRow({ PlanStepperEdits.setPlannedRIR($0, at: $1, to: 1) }, to: [8, 1, 100])
    }

    func test_theLoadEditor_movesTheBaseOnceEveryBackOffRowAgrees() throws {
        try assertMovesTheBaseOnTheLastRow({ PlanStepperEdits.setPlannedLoad($0, at: $1, to: 120) }, to: [8, 2, 120])
    }

    func test_aBodyweightLift_takesNoLoadBaseFromItsRows() throws {
        let i = item(0, id: "hanging_knee_raise")
        i.plannedLoadsBySet = [240, 240, 240]
        let (ctx, s) = try stored(i)
        save(ctx, s)
        XCTAssertEqual(i.suggestedLoad, 0)
    }

    func test_aSwap_dropsTheOldLiftsLoadBase() throws {
        let i = item()
        let (ctx, s) = try stored(i)
        let vm = SessionScreenViewModel(session: s)
        vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "hanging_knee_raise" }), context: ctx)
        vm.persist(using: ctx)
        XCTAssertEqual(i.exerciseId, "hanging_knee_raise")
        XCTAssertEqual(i.suggestedLoad, 0)
        XCTAssertEqual(i.plannedLoadsBySet.filter { $0 > 0 }, [])
    }
}

// MARK: - A save keeps every stored set

@MainActor
final class SaveKeepsStoredSetsTests: SkipSessionTestCase {
    private func stored(_ item: SessionItem) throws -> (ModelContext, Session, SessionScreenViewModel) {
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), item)
        try ctx.save(); pin(at(12, 18, 18))
        return (ctx, s, SessionScreenViewModel(session: s))
    }
    private func eight() -> SessionItem {
        let i = item()
        i.targetSets = 8
        i.plannedRepsBySet = Array(repeating: 8, count: 8); i.plannedRIRsBySet = Array(repeating: 2, count: 8)
        i.plannedLoadsBySet = (0..<8).map { 100 + Double($0) }
        return i
    }

    func test_everyStoredSetIsShown() throws {
        let (_, _, vm) = try stored(eight())
        XCTAssertEqual(vm.exercises[0].targetSets, 8)
        XCTAssertEqual(vm.exercises[0].sets.map(\.plannedLoad), (0..<8).map { 100 + Double($0) })
    }

    func test_aSkippedRowPastTheCount_isShown() throws {
        let i = item()
        i.restPausePatternsBySet = ["", "", "", "", "SKIP"]
        let (_, _, vm) = try stored(i)
        XCTAssertEqual(vm.exercises[0].sets.count, 5)
    }

    func test_aSave_keepsEverySet_andAddSetStillStopsAtSix() throws {
        let i = eight()
        let (ctx, _, vm) = try stored(i)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        vm.persist(using: ctx)
        XCTAssertEqual(i.targetSets, 8)
        XCTAssertEqual(i.plannedLoadsBySet, (0..<8).map { 100 + Double($0) })
    }

    func test_aSave_neverShortensAnArray() throws {
        let i = item()
        i.plannedRepsBySet = [8, 8, 8, 0, 9, 7]; i.plannedLoadsBySet = [100, 100, 100, 0, 90, 80]; i.plannedRIRsBySet = [2, 2, 2, 0, 3, 3]
        let (ctx, _, vm) = try stored(i)
        vm.persist(using: ctx)
        XCTAssertEqual(i.plannedRepsBySet.count, 6); XCTAssertEqual(Array(i.plannedRepsBySet.suffix(2)), [9, 7])
        XCTAssertEqual(Array(i.plannedLoadsBySet.suffix(2)), [90, 80]); XCTAssertEqual(Array(i.plannedRIRsBySet.suffix(2)), [3, 3])
    }

    func test_aSave_leavesASetCountItDidNotChange() throws {
        let i = item()
        let (ctx, _, vm) = try stored(i)
        i.targetSets = 5                       // changed elsewhere while the screen is open
        vm.persist(using: ctx)
        XCTAssertEqual(i.targetSets, 5)
    }

    func test_addSet_writesTheNewCount() throws {
        let i = item()
        let (ctx, _, vm) = try stored(i)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        XCTAssertEqual(i.targetSets, 4)
        i.targetSets = 2
        vm.persist(using: ctx)
        XCTAssertEqual(i.targetSets, 2, "written once, by the save Add Set made")
    }
}

// MARK: - A save writes what the screen owns and keeps the rest

@MainActor
final class SaveKeepsStoredValuesTests: SkipSessionTestCase {
    private func stored(_ item: SessionItem) throws -> (ModelContext, SessionScreenViewModel) {
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), item)
        try ctx.save(); pin(at(12, 18, 18))
        return (ctx, SessionScreenViewModel(session: s))
    }
    private func logged() -> SessionItem {
        let i = item(); done(i, reps: 8); return i
    }

    func test_thePlanOfAnUnplannedRow_isKept() throws {
        let i = item()
        i.plannedRepsBySet = [8, 8, 8, 10]; i.plannedLoadsBySet = [100, 100, 100, 90]; i.plannedRIRsBySet = [2, 2, 2, 3]
        let (ctx, vm) = try stored(i)
        vm.persist(using: ctx)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 10]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 100, 90]); XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 2, 3])
    }

    func test_whatAnUnloggedRowStores_isKept() throws {
        let i = logged()
        i.actualReps = [8, 8, 8, 0]; i.actualLoads = [100, 100, 100, 95]; i.actualRIRs = [2, 2, 2, 2]; i.setFeedbackBySet = ["", "", "", "fatigue"]
        let (ctx, vm) = try stored(i)
        vm.persist(using: ctx)
        XCTAssertEqual(i.actualLoads, [100, 100, 100, 95]); XCTAssertEqual(i.actualRIRs, [2, 2, 2, 2]); XCTAssertEqual(i.setFeedbackBySet, ["", "", "", "fatigue"])
    }

    func test_theFlagOnALoggedSet_isKept() throws {
        let i = logged()
        i.setFeedbackBySet = ["soreness", "", ""]
        let (ctx, vm) = try stored(i)
        vm.persist(using: ctx)
        XCTAssertEqual(i.setFeedbackBySet.prefix(3), ["soreness", "", ""])
    }

    func test_aLoggedSetSkippedNow_losesItsWork() throws {
        let i = logged()
        let (ctx, vm) = try stored(i)
        vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        XCTAssertEqual(Array(i.actualReps.prefix(3)), [0, 8, 8]); XCTAssertEqual(Array(i.actualLoads.prefix(3)), [0, 100, 100])
        XCTAssertEqual(i.actualRIRs.first, RIREntry.unset)
    }

    func test_aSkippedSetLoggedNow_losesTheSkipsReason() throws {
        let i = item()
        done(i, reps: nil); i.setFeedbackBySet = ["pain", "", ""]
        let (ctx, vm) = try stored(i)
        vm.exercises[0].sets[0].status = .completed; vm.exercises[0].sets[0].actualReps = 8; vm.exercises[0].sets[0].actualLoad = 100
        vm.persist(using: ctx)
        XCTAssertEqual(i.setFeedbackBySet.first, "")
    }

    func test_anRIRTakenOffALoggedSet_isUnset() throws {
        let i = logged()
        let (ctx, vm) = try stored(i)
        vm.exercises[0].sets[0].actualRIR = nil
        vm.persist(using: ctx)
        XCTAssertEqual(i.actualRIRs.first, RIREntry.unset)
    }

    func test_addSet_movesTheStoredRowsDownWithTheScreens() throws {
        let i = logged()
        i.actualReps = [8, 8, 8, 6]; i.actualLoads = [100, 100, 100, 80]; i.actualRIRs = [2, 2, 2, 1]; i.setFeedbackBySet = ["", "", "", "fatigue"]
        let (ctx, vm) = try stored(i)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        XCTAssertEqual(i.actualReps, [8, 8, 8, 0, 6]); XCTAssertEqual(i.actualLoads, [100, 100, 100, 0, 80])
        XCTAssertEqual(i.setFeedbackBySet, ["", "", "", "", "fatigue"])
    }

    func test_aSwap_leavesNothingOfTheOldLiftOnItsRows() throws {
        let i = item()
        i.actualReps = [0, 0, 0, 0]; i.actualLoads = [0, 0, 0, 95]; i.setFeedbackBySet = ["", "", "", "fatigue"]
        let (ctx, vm) = try stored(i)
        vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "hanging_knee_raise" }), context: ctx)
        vm.persist(using: ctx)
        XCTAssertEqual(i.actualLoads.filter { $0 > 0 }, []); XCTAssertEqual(i.setFeedbackBySet.filter { !$0.isEmpty }, [])
    }
}

// MARK: - A save does not rewrite a drop it did not change

@MainActor
final class SaveKeepsTheDropNoteTests: SkipSessionTestCase {
    private let note = "Dropped to 60 for 3"

    private func stored() throws -> (SessionItem, ModelContext, SessionScreenViewModel) {
        let i = item(); done(i, reps: 8)
        i.dropSetPatternsBySet = ["", note, ""]
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i)
        try ctx.save(); pin(at(12, 18, 18))
        return (i, ctx, SessionScreenViewModel(session: s))
    }

    func test_aSave_keepsIt() throws {
        let (i, ctx, vm) = try stored()
        vm.persist(using: ctx)
        XCTAssertEqual(i.dropSetPatternsBySet[1], note)
    }

    func test_loggingTheEditedSet_keepsIt() throws {
        let (i, ctx, vm) = try stored()
        let id = vm.exercises[0].id, set = vm.exercises[0].sets[1].index
        vm.editSet(exerciseID: id, setIndex: set, context: ctx)
        vm.saveEditedSet(exerciseID: id, setIndex: set, context: ctx)
        XCTAssertEqual(i.dropSetPatternsBySet[1], note)
    }

    func test_aChangedDrop_isWritten() throws {
        let (i, ctx, vm) = try stored()
        vm.exercises[0].sets[1].dropSets = [DropSetEntry(loadText: "55", repsText: "4")]
        vm.persist(using: ctx)
        XCTAssertEqual(i.dropSetPatternsBySet[1], "55x4")
    }
}

// MARK: - The set stepper on an item above six sets

@MainActor
final class SetStepperAboveSixTests: SkipSessionTestCase {
    /// Eight stored rows, the first `logged` of them done, each with its own numbers.
    private func eight(logged: Int) throws -> SessionItem {
        let i = item()
        i.targetSets = 8
        i.plannedRepsBySet = [8, 8, 8, 8, 8, 8, 8, 9]; i.plannedLoadsBySet = [100, 100, 100, 100, 100, 100, 100, 95]
        i.plannedRIRsBySet = [2, 2, 2, 2, 2, 2, 2, 1]
        i.actualReps = (0..<8).map { $0 < logged ? 8 : 0 }; i.actualLoads = (0..<8).map { $0 < logged ? 100 : 0 }
        let ctx = try context()
        session(ctx, block(ctx), at(12, 18, 5), i)
        try ctx.save()
        return i
    }

    private func rows(_ i: SessionItem) -> [[Double]] {
        [i.plannedRepsBySet.map(Double.init), i.plannedLoadsBySet, i.plannedRIRsBySet.map(Double.init), i.actualReps.map(Double.init), i.actualLoads]
    }

    func test_itsOwnCountIsInRange() throws {
        XCTAssertEqual(PlanStepperEdits.setRange(try eight(logged: 0)), 1...8)
        XCTAssertEqual(PlanStepperEdits.setRange(try eight(logged: 7)), 6...8)
    }

    /// `rows` with the three planned arrays ending at `count`: "-" drops the removed set's planned row. The logged arrays are whole.
    private func endingThePlan(_ rows: [[Double]], at count: Int) -> [[Double]] {
        rows.prefix(3).map { Array($0.prefix(count)) } + rows.dropFirst(3)
    }

    func test_everyCountItOffers_keepsEveryStoredRow() throws {
        for logged in [0, 7] {
            let i = try eight(logged: logged), before = rows(i)
            while i.targetSets > PlanStepperEdits.setRange(i).lowerBound {
                let was = i.targetSets
                PlanStepperEdits.setSets(i, to: was - 1)
                guard i.targetSets < was else { break }      // held at the logged sets
                XCTAssertEqual(rows(i), endingThePlan(before, at: i.targetSets), "\(logged) logged, at \(i.targetSets) sets")
            }
            XCTAssertEqual(i.targetSets, logged == 0 ? 1 : 7)
            XCTAssertEqual(rows(i), endingThePlan(before, at: i.targetSets))
        }
    }
}

// MARK: - A Program tab edit leaves the rows past the set count alone

@MainActor
final class ProgramTabKeepsRowsPastTheCountTests: SkipSessionTestCase {
    /// Three planned sets and a stored fourth row with its own numbers.
    private func stored() throws -> (SessionItem, ModelContext, Session) {
        let i = item()
        i.plannedRepsBySet = [8, 8, 8, 11]; i.plannedLoadsBySet = [100, 100, 100, 90]; i.plannedRIRsBySet = [2, 2, 2, 3]
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i)
        try ctx.save()
        return (i, ctx, s)
    }

    /// An edit as the Program tab runs it: the view's watchers answer a base that moved.
    private func onProgramTab(_ i: SessionItem, _ edit: () throws -> Void) rethrows {
        let reps = i.targetReps, rir = i.targetRIR
        try edit()
        if i.targetReps != reps { PlanStepperEdits.followBaseReps(i) }
        if i.targetRIR != rir { PlanStepperEdits.followBaseRIR(i) }
    }

    func test_repsOnEveryBackOffRow_moveTheBase_andKeepTheFourth() throws {
        let (i, _, _) = try stored()
        for k in 0..<3 { onProgramTab(i) { PlanStepperEdits.setPlannedReps(i, at: k, to: 9) } }
        XCTAssertEqual(i.targetReps, 9)
        XCTAssertEqual(i.plannedRepsBySet, [9, 9, 9, 11])
    }

    func test_rirOnEveryBackOffRow_movesTheBase_andKeepsTheFourth() throws {
        let (i, _, _) = try stored()
        for k in 0..<3 { onProgramTab(i) { PlanStepperEdits.setPlannedRIR(i, at: k, to: 1) } }
        XCTAssertEqual(i.targetRIR, 1)
        XCTAssertEqual(i.plannedRIRsBySet, [1, 1, 1, 3])
    }

    func test_aLoadEditOnEveryBackOffRow_movesTheBase_andKeepsTheFourth() throws {
        let (i, _, _) = try stored()
        for k in 0..<3 { onProgramTab(i) { PlanStepperEdits.setPlannedLoad(i, at: k, to: 105) } }
        XCTAssertEqual(i.suggestedLoad, 105)
        XCTAssertEqual(i.plannedLoadsBySet, [105, 105, 105, 90])
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 11]); XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 2, 3])
    }

    func test_theWorkSetsStepper_dropsTheRemovedRow_andKeepsTheRowsPastTheCount() throws {
        let (i, _, _) = try stored()
        onProgramTab(i) { PlanStepperEdits.setSets(i, to: 2) }
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 0, 11]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 0, 90])
        XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 0, 3])
    }

    func test_theWorkSetsStepper_withNothingPastTheCount_endsTheRowsAtTheNewCount() throws {
        for extra in [[], [0]] {
            let (i, _, _) = try stored()
            i.plannedRepsBySet = [8, 8, 8] + extra; i.plannedLoadsBySet = [100, 100, 100] + extra.map(Double.init)
            i.plannedRIRsBySet = [2, 2, 2] + extra
            onProgramTab(i) { PlanStepperEdits.setSets(i, to: 2) }
            XCTAssertEqual(i.plannedRepsBySet, [8, 8]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100])
            XCTAssertEqual(i.plannedRIRsBySet, [2, 2])
        }
    }

    func test_theWorkSetsStepper_neverDropsALoggedRow() throws {
        let (i, _, _) = try stored()
        i.actualReps = [8, 8, 8]; i.actualLoads = [100, 100, 100]
        onProgramTab(i) { PlanStepperEdits.setSets(i, to: 1) }
        XCTAssertEqual(i.targetSets, 3)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 11]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 100, 90])
        XCTAssertEqual(i.actualReps, [8, 8, 8])
    }

    func test_theWorkSetsStepper_onATopSetItem_keepsTheRowPastItsLayout() throws {
        let (i, _, _) = try stored()
        i.plannedRepsBySet = [8, 8, 8, 5, 11]; i.plannedLoadsBySet = [100, 100, 100, 120, 90]; i.plannedRIRsBySet = [2, 2, 2, 1, 3]
        i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        onProgramTab(i) { PlanStepperEdits.setSets(i, to: 2) }
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 5, 0, 11]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 120, 0, 90])
        XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 1, 0, 3])
    }

    /// Change prescription, applied as the sheet does it.
    private func change(_ i: SessionItem, _ ctx: ModelContext, _ s: Session, _ edit: (inout ChangePrescriptionModel) -> Void) throws {
        var model = ChangePrescriptionModel(session: s, item: i, context: ctx, scope: .thisSession, now: at(12, 18, 18))
        edit(&model)
        let plan = try XCTUnwrap(model.plan())
        try onProgramTab(i) { _ = try model.apply(plan).get() }
    }

    func test_changePrescription_repsAndRIR_keepTheFourth() throws {
        let (i, ctx, s) = try stored()
        try change(i, ctx, s) { $0.changeReps = true; $0.repLow = 10; $0.repHigh = 12; $0.changeRIR = true; $0.rirLow = 1; $0.rirHigh = 1 }
        XCTAssertEqual(i.plannedRepsBySet, [10, 10, 10, 11]); XCTAssertEqual(i.plannedRIRsBySet, [1, 1, 1, 3])
        XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 100, 90])
    }

    func test_changePrescription_oneSetFewer_keepsTheFourth() throws {
        let (i, ctx, s) = try stored()
        try change(i, ctx, s) { $0.setDelta = -1 }
        XCTAssertEqual(i.targetSets, 2)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 0, 11]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 0, 90])
    }

    func test_theRIRStepper_writesTheSetsAndKeepsTheFourth() throws {
        let (i, _, _) = try stored()
        onProgramTab(i) { PlanStepperEdits.setRIR(i, to: 0) }
        XCTAssertEqual(i.plannedRIRsBySet, [0, 0, 0, 3])
    }
}

// MARK: - A save on a finished session does not fill empty planned rows

@MainActor
final class FinishedSessionKeepsEmptyPlansTests: SkipSessionTestCase {
    /// Three logged sets whose planned loads, reps and RIRs were never written, under a base that has a load.
    private func saved(_ status: SessionStatus) throws -> SessionItem {
        let i = item()
        i.plannedRepsBySet = [0, 0, 0]; i.plannedLoadsBySet = [0, 0, 0]; i.plannedRIRsBySet = []
        done(i, reps: 8)
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i, status: status)
        try ctx.save(); pin(at(12, 18, 18))
        let vm = SessionScreenViewModel(session: s)
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "note", context: ctx)
        XCTAssertEqual(i.sessionNote, "note")
        return i
    }

    func test_aFinishedSession_keepsThemEmpty() throws {
        let i = try saved(.completed)
        XCTAssertEqual(i.plannedRepsBySet, [0, 0, 0]); XCTAssertEqual(i.plannedLoadsBySet, [0, 0, 0])
        XCTAssertEqual(i.plannedRIRsBySet.filter { $0 != 0 }, [])
        XCTAssertEqual(i.suggestedLoad, 100)
    }

    func test_anOpenSession_stillWritesThePlanItShows() throws {
        let i = try saved(.planned)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 100])
        XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 2])
    }

    func test_aSwapOnAFinishedSession_stillSizesThePlan() throws {
        let i = item()
        let ctx = try context(), b = block(ctx)
        let earlier = item(60, id: "hammer_curl"); done(earlier, reps: 8, load: 60)
        session(ctx, b, at(12, 11, 5), earlier, status: .completed)
        let s = session(ctx, b, at(12, 18, 5), i, status: .completed)
        try ctx.save(); pin(at(12, 18, 18))
        let vm = SessionScreenViewModel(session: s)
        vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "hammer_curl" }), context: ctx)
        vm.persist(using: ctx)
        XCTAssertGreaterThan(i.plannedLoadsBySet.first ?? 0, 0)
    }
}

// MARK: - A save never adds a blank element

@MainActor
final class SaveAddsNoBlankElementTests: SkipSessionTestCase {
    /// Every per-row array of an item, as stored.
    private func rows(_ i: SessionItem) -> [String] {
        ["\(i.plannedRepsBySet)", "\(i.plannedLoadsBySet)", "\(i.plannedRIRsBySet)", "\(i.actualReps)", "\(i.actualLoads)",
         "\(i.actualRIRs)", "\(i.usedRestPauseFlags)", "\(i.restPausePatternsBySet)", "\(i.dropSetPatternsBySet)",
         "\(i.setFeedbackBySet)", "\(i.pumpRatingsBySet)", "\(String(describing: i.setRolesBySet))"]
    }

    private func decision(_ i: SessionItem, _ s: Session) -> String {
        let r = CoachingEngine.recommend(for: i, policy: .shipped, minLoadIncrement: 5, unit: .lb,
                                         priorExposureWasRIRHold: false, ratingsUninformative: false)
        return "\(String(describing: r?.nextSuggestedLoad)) \(r?.message ?? "-")"
    }

    func test_aNoteOnAThreeSetLiftWithNoRepBand_leavesItsArraysAndTheDecision() throws {
        let i = item()
        i.repMin = nil; i.repMax = nil
        done(i, reps: 6)
        i.usedRestPauseFlags = [false, false, false]; i.restPausePatternsBySet = ["", "", ""]; i.dropSetPatternsBySet = ["", "", ""]
        i.setFeedbackBySet = ["", "", ""]; i.pumpRatingsBySet = [0, 0, 0]
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i, status: .completed)
        try ctx.save(); pin(at(12, 18, 18))
        let before = rows(i), decided = decision(i, s)
        let vm = SessionScreenViewModel(session: s)
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "note", context: ctx)
        XCTAssertEqual(i.sessionNote, "note")
        XCTAssertEqual(rows(i), before)
        XCTAssertEqual(decision(i, s), decided)
    }

    func test_loggingTheFirstSet_addsNoBlankElement() throws {
        let i = item()
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i)
        try ctx.save(); pin(at(12, 18, 18))
        let vm = SessionScreenViewModel(session: s)
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        XCTAssertEqual(i.actualReps, [8]); XCTAssertEqual(i.actualLoads, [100])
        XCTAssertEqual(i.actualRIRs, []); XCTAssertEqual(i.usedRestPauseFlags, []); XCTAssertEqual(i.restPausePatternsBySet, [])
        XCTAssertEqual(i.dropSetPatternsBySet, []); XCTAssertEqual(i.setFeedbackBySet, []); XCTAssertEqual(i.pumpRatingsBySet, [])
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8])
    }

    func test_aSkippedRow_isInEveryArray() throws {
        let i = item()
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), i)
        try ctx.save(); pin(at(12, 18, 18))
        let vm = SessionScreenViewModel(session: s)
        vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 4, reason: .none, context: ctx)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 0]); XCTAssertEqual(i.plannedLoadsBySet, [100, 100, 100, 0])
        XCTAssertEqual(i.plannedRIRsBySet, [2, 2, 2, 0])
        XCTAssertEqual(i.actualReps, [0, 0, 0, 0]); XCTAssertEqual(i.actualLoads, [0, 0, 0, 0])
        XCTAssertEqual(i.actualRIRs, RIREntry.unsetArray(count: 4)); XCTAssertEqual(i.usedRestPauseFlags, [false, false, false, false])
        XCTAssertEqual(i.restPausePatternsBySet, ["", "", "", "SKIP"]); XCTAssertEqual(i.dropSetPatternsBySet, ["", "", "", ""])
        XCTAssertEqual(i.setFeedbackBySet.count, 4); XCTAssertEqual(i.pumpRatingsBySet, [0, 0, 0, 0])
    }

    func test_addSet_opensNoBlankRowWhereThereIsNothingToMove() throws {
        let i = item()
        i.plannedRepsBySet = [8, 8, 8, 0]; i.plannedLoadsBySet = [100, 100, 100, 0]; i.plannedRIRsBySet = [2, 2, 2, 0]
        i.insertBlankRow(at: 3)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 0])
        i.plannedRepsBySet = [8, 8, 8, 11]
        i.insertBlankRow(at: 3)
        XCTAssertEqual(i.plannedRepsBySet, [8, 8, 8, 0, 11])
    }
}

// MARK: - An added exercise stores a rep band

@MainActor
final class AddExerciseStoresARepBandTests: SkipSessionTestCase {
    /// Adds a leg extension from the Program tab or the session screen and returns the new item.
    private func add(to s: Session, onProgramTab: Bool, _ ctx: ModelContext) throws -> SessionItem {
        let lift = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "leg_extension" })
        if onProgramTab { ProgramDayDetailView.attachExercise(lift, to: s, context: ctx) }
        else { SessionScreenViewModel(session: s).addExercise(lift, context: ctx) }
        return try XCTUnwrap(s.items.first { $0.exerciseId == "leg_extension" })
    }

    func test_withNothingToCopy_theRulebookBandIsStored() throws {
        for onProgramTab in [false, true] {
            let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), item())
            try ctx.save(); pin(at(12, 18, 18))
            let i = try add(to: s, onProgramTab: onProgramTab, ctx)
            let band = RepRangeRulebook.range(forExerciseId: "leg_extension")
            XCTAssertEqual([i.repMin, i.repMax], [band.min, band.max], "Program tab: \(onProgramTab)")
        }
    }

    func test_aBandCopiedFromTheSameWave_isKept() throws {
        for onProgramTab in [false, true] {
            let ctx = try context(), b = block(ctx)
            let earlier = item(id: "leg_extension", wave: "b"); earlier.repMin = 6; earlier.repMax = 9
            session(ctx, b, at(12, 11, 5), earlier, status: .completed)
            let s = session(ctx, b, at(12, 18, 5), week: 2, item(wave: "b"))
            try ctx.save(); pin(at(12, 18, 18))
            let i = try add(to: s, onProgramTab: onProgramTab, ctx)
            XCTAssertEqual([i.repMin, i.repMax], [6, 9], "Program tab: \(onProgramTab)")
        }
    }
}

// MARK: - A rep range derived from the planned rows ignores rows holding 0

@MainActor
final class DerivedRepRangeIgnoresZeroRowsTests: SkipSessionTestCase {
    private func decision(planned: [Int], reps: Int) -> String {
        let i = item()
        i.repMin = nil; i.repMax = nil
        i.plannedRepsBySet = planned
        done(i, reps: reps)
        let r = CoachingEngine.recommend(for: i, policy: .shipped, minLoadIncrement: 5, unit: .lb, priorExposureWasRIRHold: false, ratingsUninformative: false)
        return "\(String(describing: r?.nextSuggestedLoad)) \(r?.message ?? "-")"
    }

    func test_aZeroRowIsNotTheBottomOfTheRange() {
        XCTAssertEqual(decision(planned: [8, 8, 8, 0], reps: 5), decision(planned: [8, 8, 8], reps: 5))
    }

    func test_rowsThatAllHoldZero_useTheTargetReps() {
        XCTAssertEqual(decision(planned: [0, 0, 0], reps: 5), decision(planned: [8, 8, 8], reps: 5))
    }
}

// MARK: - "Add exercise" builds the same item on both screens

@MainActor
final class AddExerciseOneBuilderTests: SkipSessionTestCase {
    private func added(_ id: String, onProgramTab: Bool) throws -> SessionItem {
        let ctx = try context(), s = session(ctx, block(ctx), at(12, 18, 5), item(id: "lat_pulldown"))
        try ctx.save(); pin(at(12, 18, 18))
        let lift = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == id })
        if onProgramTab { ProgramDayDetailView.attachExercise(lift, to: s, context: ctx) }
        else { SessionScreenViewModel(session: s).addExercise(lift, context: ctx) }
        return try XCTUnwrap(s.items.first { $0.exerciseId == id })
    }

    private func prescription(_ i: SessionItem) -> [String] {
        ["\(i.targetSets)", "\(i.targetReps)", "\(i.targetRIR)", "\(String(describing: i.repMin))-\(String(describing: i.repMax))",
         "\(i.plannedRepsBySet)", "\(i.plannedRIRsBySet)", "\(i.plannedLoadsBySet)"]
    }

    func test_bothScreensGiveTheSameSetsRepsRIRAndBand() throws {
        for (id, reps) in [("bench_press", 10), ("leg_extension", 12)] {
            let today = try added(id, onProgramTab: false), program = try added(id, onProgramTab: true)
            XCTAssertEqual([today.targetSets, today.targetReps, today.targetRIR], [3, reps, 2], id)
            XCTAssertEqual(prescription(program), prescription(today), id)
        }
    }
}

// MARK: - Apply to block and apply forward copy rows, RIRs, roles and top spec together

@MainActor
final class ApplyCopiesTheWholePlanTests: SkipSessionTestCase {
    private func check(_ apply: (Session, ModelContext) -> Void, file: StaticString = #filePath, line: UInt = #line) throws {
        let ctx = try context(), b = block(ctx)
        let source = session(ctx, b, at(12, 11, 5), item(), status: .completed); source.programIndex = 1
        // Apply to block reads the real clock, so the target is ahead of today whenever this runs.
        let later = session(ctx, b, Date(timeIntervalSinceNow: 14 * 86_400), week: 2, item()); later.programIndex = 2
        let s = source.items[0]
        s.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1); s.topRepMin = 3; s.topRepMax = 5; s.topRIR = 1
        s.plannedRepsBySet = [8, 7, 6, 3]; s.plannedRIRsBySet = [3, 2, 1, 1]; s.plannedLoadsBySet = [100, 100, 100, 120]
        try ctx.save(); pin(at(12, 18, 18))
        apply(source, ctx)
        let t = later.items[0]
        XCTAssertEqual(t.plannedRepsBySet, [8, 7, 6, 3], file: file, line: line)
        XCTAssertEqual(t.plannedRIRsBySet, [3, 2, 1, 1], file: file, line: line)
        XCTAssertEqual(t.plannedLoadsBySet, [100, 100, 100, 120], file: file, line: line)
        XCTAssertEqual(t.setRolesBySet, s.setRolesBySet, file: file, line: line)
        XCTAssertEqual([t.topRepMin, t.topRepMax, t.topRIR], [3, 5, 1], file: file, line: line)
    }

    func test_applyToBlock() throws {
        try check { ProgramPlanPropagationService.applyToBlock(from: $0, in: $1) }
    }

    func test_applyForward() throws {
        try check { ProgramPlanPropagationService.applyPlanEditsForward(from: $0, in: $1, now: self.at(12, 18, 18)) }
    }
}

// MARK: - Propagating an added exercise copies planned rows up to the prescribed count, with roles

@MainActor
final class PropagateAddedExerciseRowsTests: SkipSessionTestCase {
    private func propagated(_ shape: (SessionItem) -> Void) throws -> SessionItem {
        let ctx = try context(), b = block(ctx)
        let source = session(ctx, b, at(12, 18, 5), item()); source.programIndex = 1
        let later = session(ctx, b, at(12, 25, 5), week: 2, item(id: "lat_pulldown")); later.programIndex = 2
        shape(source.items[0])
        try ctx.save(); pin(at(12, 18, 18))
        SessionScreenViewModel(session: source).propagateAddedExerciseForward(exerciseId: "bench_press", context: ctx)
        return try XCTUnwrap(later.items.first { $0.exerciseId == "bench_press" })
    }

    func test_theSpareRowIsNotCopied() throws {
        let t = try propagated { i in
            i.plannedRepsBySet = [8, 8, 8, 8]; i.plannedRIRsBySet = [2, 2, 2, 2]; i.plannedLoadsBySet = [100, 100, 100, 100]
        }
        XCTAssertEqual(t.plannedRepsBySet, [8, 8, 8]); XCTAssertEqual(t.plannedRIRsBySet, [2, 2, 2]); XCTAssertEqual(t.plannedLoadsBySet, [100, 100, 100])
        XCTAssertEqual([t.actualReps.count, t.actualLoads.count, t.actualRIRs.count], [3, 3, 3])
    }

    func test_aTopSetComesWithItsRoleAndSpec() throws {
        let t = try propagated { i in
            i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1); i.topRepMin = 3; i.topRepMax = 5; i.topRIR = 1
            i.plannedRepsBySet = [8, 8, 8, 3]; i.plannedRIRsBySet = [2, 2, 2, 1]; i.plannedLoadsBySet = [100, 100, 100, 120]
        }
        XCTAssertEqual(t.setRolesBySet, ["", "", "", "top"])
        XCTAssertEqual([t.topRepMin, t.topRepMax, t.topRIR], [3, 5, 1])
        XCTAssertEqual(t.plannedLoadsBySet, [100, 100, 100, 120])
    }
}

// MARK: - Backups made before two fields existed

@MainActor
final class OldBackupWithoutTwoFieldsTests: SkipSessionTestCase {
    func test_aBackupWithoutCustomExercisesAndDropSetsImports() throws {
        let from = try context(), b = block(from)
        let trained = item(); done(trained, reps: 8, load: 100)
        session(from, b, at(12, 14, 9), trained, status: .completed)
        from.insert(SessionHistory(date: at(12, 14, 9), weekIndex: 1, title: "Upper A", subtitle: "", totalExercises: 1, totalSets: 3, totalVolume: 2400, exercises: []))
        try from.save()
        let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: from, fileName: "old-shape-\(UUID().uuidString).json").url
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        // The shape of a backup from before either field: neither key is there at all.
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertNotNil(root.removeValue(forKey: "customExercises"))
        root["sessions"] = try XCTUnwrap(root["sessions"] as? [[String: Any]]).map { session in
            var s = session
            s["items"] = (s["items"] as? [[String: Any]])?.map { item in var i = item; XCTAssertNotNil(i.removeValue(forKey: "dropSetPatternsBySet")); return i }
            return s
        }
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        XCTAssertEqual(try BackupContentSummary.of(file: url).customExercises, 0)

        let sandbox = DefaultsSandbox(); defer { sandbox.restore() }
        let into = try context()
        let result = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: into.container, applyingDeviceSideEffects: false)
        XCTAssertEqual(result.customExerciseCount, 0)
        let sessions = try ModelContext(into.container).fetch(FetchDescriptor<Session>())
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.items.first?.dropSetPatternsBySet, [])
        XCTAssertEqual(sessions.first?.items.first?.actualLoads.prefix(3), [100, 100, 100])
        XCTAssertEqual(try ModelContext(into.container).fetch(FetchDescriptor<SessionHistory>()).count, 1)
        XCTAssertEqual(try ModelContext(into.container).fetch(FetchDescriptor<CustomExercise>()).count, 0)
    }
}

// MARK: - A session left unfinished

/// A session with logged sets that was never finished: Today's card for it, and closing it on a later day.
@MainActor
final class UnfinishedSessionTests: SkipSessionTestCase {
    /// Fri Dec 18: one of three sets logged at 17:00. It is now Mon Dec 21, 09:00.
    private func leftOpen(reason: SetFeedback? = nil) throws -> (ctx: ModelContext, open: Session, next: Session, block: MesoBlock) {
        let ctx = try context(), b = block(ctx)
        let open = session(ctx, b, at(12, 18, 5), item())
        let next = session(ctx, b, at(12, 25, 5), week: 2, item(0))
        try ctx.save()
        pin(at(12, 18, 17))
        let vm = SessionScreenViewModel(session: open)
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        if let reason { vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 2, reason: reason, context: ctx) }
        pin(at(12, 21, 9))
        return (ctx, open, next, b)
    }

    func test_today_showsItAsUnfinished_andNotAsTodaysOrUpcoming() throws {
        let (_, open, next, _) = try leftOpen()
        let all = [open, next], now = at(12, 21, 9)
        XCTAssertEqual(TodaySessions.unfinished(all, now: now).map(\.date), [open.date])
        XCTAssertEqual(TodaySessions.withoutUnfinished(all, now: now).map(\.date), [next.date])
        XCTAssertTrue(TodaySessions.unfinished(all, now: at(12, 18, 23)).isEmpty, "the same day it is today's session")
    }

    func test_today_aFlexibleBlock_showsItOnce() throws {
        let (_, open, next, b) = try leftOpen()
        b.scheduleStyle = ScheduleStyle.flexible.rawValue
        open.programIndex = 0; next.programIndex = 1
        let all = [open, next], now = at(12, 21, 9)
        XCTAssertTrue(TodaySessions.today(all, now: now) === open, "control: without the card Flexible leads with it")
        XCTAssertEqual(TodaySessions.unfinished(all, now: now).count, 1)
        let rest = TodaySessions.withoutUnfinished(all, now: now)
        XCTAssertTrue(TodaySessions.today(rest, now: now) === next)
        XCTAssertFalse(TodaySessions.upcoming(rest, now: now).contains { $0 === open })
    }

    /// Everything else Today can show is showing too, the backup warning included.
    private func cards(_ sessions: [Session]) -> [TodaySessions.Card] {
        let now = at(12, 21, 9), rest = TodaySessions.withoutUnfinished(sessions, now: now)
        return TodaySessions.cards(unfinished: !TodaySessions.unfinished(sessions, now: now).isEmpty, backupBanner: true,
                                   noProgram: false, missed: true, scheduledLine: true,
                                   upcoming: !TodaySessions.upcoming(rest, now: now).isEmpty)
    }

    func test_today_theUnfinishedCardIsFirst_onAFixedBlock() throws {
        let (_, open, next, _) = try leftOpen()
        XCTAssertEqual(cards([open, next]), [.unfinished, .backupBanner, .missed, .scheduledLine, .session, .upcoming])
    }

    func test_today_theUnfinishedCardIsFirst_onAFlexibleBlock() throws {
        let (ctx, open, next, b) = try leftOpen()
        b.scheduleStyle = ScheduleStyle.flexible.rawValue
        let later = session(ctx, b, at(12, 28, 5), week: 3, item(0))
        open.programIndex = 0; next.programIndex = 1; later.programIndex = 2
        XCTAssertEqual(cards([open, next, later]), [.unfinished, .backupBanner, .missed, .scheduledLine, .session, .upcoming])
    }

    func test_today_nothingLogged_orFinished_orSkipped_isNotUnfinished() throws {
        let ctx = try context(), b = block(ctx)
        let untouched = session(ctx, b, at(12, 11, 5), item())
        let finished = session(ctx, b, at(12, 14, 5), item(), status: .completed)
        done(finished.items[0], reps: 8)
        let onlySkips = session(ctx, b, at(12, 15, 5), item(), status: .inProgress)
        done(onlySkips.items[0], reps: nil)
        XCTAssertTrue(TodaySessions.unfinished([untouched, finished, onlySkips], now: at(12, 21, 9)).isEmpty)
    }

    func test_skipRemaining_marksPlainSkips_keepsAChosenReason_andFinishesOnItsOwnDate() throws {
        let (ctx, open, next, _) = try leftOpen(reason: .pain)
        let started = open.startedAt
        let vm = SessionScreenViewModel(session: open)
        XCTAssertTrue(vm.canSkipRemaining)
        XCTAssertEqual(vm.openSetCount, 1)
        vm.skipRemainingSets(context: ctx)
        XCTAssertTrue(vm.isSessionComplete)
        XCTAssertFalse(vm.canSkipRemaining)
        let recap = vm.buildRecap(using: ctx)
        try vm.finish(using: ctx, recap: recap)

        XCTAssertEqual(open.status, .completed)
        XCTAssertEqual(open.date, at(12, 18, 5), "its own date")
        XCTAssertEqual(open.completedAt, started, "the work ended when it was left")
        XCTAssertNil(open.isReduced, "not marked short on time")
        XCTAssertEqual(open.items[0].restPausePatternsBySet.prefix(3), ["", "SKIP", "SKIP"])
        XCTAssertEqual(open.items[0].setFeedbackBySet.prefix(3), ["", "pain", ""])
        XCTAssertEqual(open.items[0].actualReps.prefix(3).filter { $0 > 0 }.count, 1)
        XCTAssertEqual(try history(ctx), 1)
        XCTAssertGreaterThan(next.items[0].suggestedLoad, 0, "carried forward")
    }

    func test_skipRemaining_carriesForwardOnce() throws {
        let (ctx, open, next, _) = try leftOpen()
        let vm = SessionScreenViewModel(session: open)
        vm.skipRemainingSets(context: ctx)
        try vm.finish(using: ctx, recap: vm.buildRecap(using: ctx))
        next.items[0].suggestedLoad = 55
        try vm.finish(using: ctx, recap: vm.buildRecap(using: ctx))
        XCTAssertEqual(next.items[0].suggestedLoad, 55, "finishing again carries nothing")
        XCTAssertEqual(try history(ctx), 1)
    }

    /// The same rule when the last open set is logged the ordinary way on a later day.
    func test_loggingTheRestOnALaterDay_keepsItsOwnDate() throws {
        let (ctx, open, _, _) = try leftOpen()
        let vm = SessionScreenViewModel(session: open)
        for n in 2...3 { vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: n, context: ctx) }
        XCTAssertEqual(open.date, at(12, 18, 5))
        try vm.finish(using: ctx, recap: vm.buildRecap(using: ctx))
        XCTAssertEqual(open.date, at(12, 18, 5))
        XCTAssertEqual(open.completedAt, open.startedAt)
    }

    /// Controls: a session finished the day it was begun, or just past midnight, ends now.
    func test_underWayPastMidnight_endsNow_butKeepsItsDate() throws {
        let ctx = try context(), b = block(ctx)
        let s = session(ctx, b, at(12, 18, 23), item())
        try ctx.save()
        pin(at(12, 18, 23))
        let vm = SessionScreenViewModel(session: s)
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        pin(at(12, 19, 0).addingTimeInterval(20 * 60))
        for n in 2...3 { vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: n, context: ctx) }
        XCTAssertEqual(s.completedAt, at(12, 19, 0).addingTimeInterval(20 * 60))
        XCTAssertEqual(s.date, at(12, 18, 23))
    }

    func test_aPastDatedSessionBegunToday_isDatedToday_asBefore() throws {
        let ctx = try context(), b = block(ctx)
        let s = session(ctx, b, at(12, 18, 5), item())
        try ctx.save()
        pin(at(12, 21, 9))
        let vm = SessionScreenViewModel(session: s)
        for n in 1...3 { vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: n, context: ctx) }
        XCTAssertEqual(s.date, at(12, 21, 9))
    }

    func test_onceClosed_blockEditsAreNoLongerRefused() throws {
        let (ctx, open, _, b) = try leftOpen()
        let plan = { SessionItemEditService.planReplace(meso: b, dayLabel: "Upper A", from: "bench_press", to: "incline_db_press",
                                                        scope: .allRemaining, context: ctx, now: self.at(12, 21, 9)) }
        XCTAssertThrowsError(try SessionItemEditService.apply(plan(), in: ctx), "control: refused while it is open") {
            XCTAssertEqual($0 as? SessionItemEditService.ReplaceError, .sessionInProgress)
        }
        let vm = SessionScreenViewModel(session: open)
        vm.skipRemainingSets(context: ctx)
        try vm.finish(using: ctx, recap: vm.buildRecap(using: ctx))
        XCTAssertEqual(try SessionItemEditService.apply(plan(), in: ctx).sessionsChanged, 1)
    }
}

// MARK: - A swap made twice running

/// Three "Upper A" sessions a week apart plan bench press: the first two were done with the incline dumbbell press instead.
@MainActor
final class RepeatedSwapTests: SkipSessionTestCase {
    private let bench = "bench_press", incline = "incline_db_press"

    private func make(previous: String? = nil) throws -> (ctx: ModelContext, block: MesoBlock, today: Session, later: [Session]) {
        let ctx = try context(), b = block(ctx)
        let before = session(ctx, b, at(12, 11, 5), item(id: previous ?? incline), status: .completed)
        done(before.items[0], reps: 8)
        before.completedAt = at(12, 11, 18)
        let today = session(ctx, b, at(12, 18, 5), week: 2, item(id: incline), status: .completed)
        done(today.items[0], reps: 8)
        today.completedAt = at(12, 18, 18)
        let later = [at(12, 25, 5), at(12, 32, 5)].enumerated().map { session(ctx, b, $1, week: 3 + $0, item(id: bench)) }
        try ctx.save()
        pin(at(12, 18, 19))
        return (ctx, b, today, later)
    }

    private func offers(_ m: (ctx: ModelContext, block: MesoBlock, today: Session, later: [Session])) -> [RepeatedSwap] {
        RepeatedSwap.offers(after: m.today, context: m.ctx, now: at(12, 18, 19))
    }

    func test_usedTwiceRunning_isOffered() throws {
        let m = try make()
        XCTAssertEqual(offers(m), [RepeatedSwap(day: "Upper A", from: bench, to: incline)])
    }

    /// A lift of the lifter's own is named as its card names it, never by its id.
    func test_theQuestion_namesTheLiftsAsTheCardsDo() throws {
        let m = try make()
        m.today.items[0].exerciseNameSnapshot = "My Incline Press"
        m.later[0].items[0].exerciseNameSnapshot = "My Bench"
        let offer = try XCTUnwrap(offers(m).first)
        XCTAssertEqual(RepeatedSwapText.title(offer), "Use My Incline Press from now on?")
        XCTAssertTrue(RepeatedSwapText.message(offer, sessions: 2).contains("where the plan has My Bench."))
    }

    func test_usedOnce_isNotOffered() throws {
        XCTAssertTrue(offers(try make(previous: bench)).isEmpty)
    }

    func test_yes_replacesInEveryRemainingSessionOfTheDay() throws {
        let m = try make()
        let offer = try XCTUnwrap(offers(m).first)
        XCTAssertEqual(try SessionItemEditService.apply(offer.plan(in: m.block, context: m.ctx, now: at(12, 18, 19)), in: m.ctx).sessionsChanged, 2)
        XCTAssertEqual(m.later.map { $0.items[0].exerciseId }, [incline, incline])
        XCTAssertTrue(offers(m).isEmpty, "the plan has it now")
    }

    func test_no_isRemembered_forThatPairOnThatDay() throws {
        let m = try make()
        let offer = try XCTUnwrap(offers(m).first)
        try offer.decline(in: m.block, context: m.ctx)
        XCTAssertTrue(offers(m).isEmpty)
        XCTAssertEqual(m.later.map { $0.items[0].exerciseId }, [bench, bench])
        XCTAssertEqual(m.block.declinedSwaps, ["Upper A|bench_press|incline_db_press"])
    }

    func test_no_survivesABackupAndRestore() throws {
        let m = try make()
        try XCTUnwrap(offers(m).first).decline(in: m.block, context: m.ctx)
        let file = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: m.ctx)
        addTeardownBlock { try? FileManager.default.removeItem(at: file.url) }
        let other = try context()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: file.url, modelContainer: other.container, applyingDeviceSideEffects: false)
        XCTAssertEqual(try other.fetch(FetchDescriptor<MesoBlock>()).first?.declinedSwaps, ["Upper A|bench_press|incline_db_press"])
    }

    func test_anotherSessionInProgress_nothingIsAsked() throws {
        let m = try make()
        m.later[1].status = .inProgress
        XCTAssertTrue(offers(m).isEmpty)
    }

    // MARK: The record of what a Swap replaced

    private typealias Made = (ctx: ModelContext, block: MesoBlock, today: Session, later: [Session])

    private func previousSession(_ m: Made) -> Session { m.block.sessions.min { $0.date < $1.date }! }

    private func add(_ id: String, order: Int, to s: Session) {
        let extra = item(id: id); extra.order = order
        s.items.append(extra)
    }

    private func names(_ s: Session) -> [String] { s.items.sorted { $0.order < $1.order }.map(\.exerciseId) }

    /// Control: the rule by position and the planner both refuse this too.
    func test_theSameTwoLiftsInSwappedOrder_isNotAsked() throws {
        let m = try make()
        add(bench, order: 2, to: m.today)
        add(bench, order: 0, to: previousSession(m))
        m.later.forEach { add(incline, order: 2, to: $0) }
        XCTAssertTrue(offers(m).isEmpty)
    }

    func test_withoutARecord_aLiftPlannedInALaterSessionOfTheDay_isNotAsked() throws {
        let m = try make()
        m.later[1].items[0].exerciseId = incline
        XCTAssertTrue(offers(m).isEmpty)
    }

    func test_aRecordedSwap_isAsked_aboutTheRecordedLift_wherverThePlanHasItNow() throws {
        let m = try make()
        m.today.items[0].replacedExerciseId = bench
        previousSession(m).items[0].replacedExerciseId = bench
        m.later.forEach { $0.items[0].order = 2; add("cable_fly", order: 1, to: $0) }
        XCTAssertEqual(offers(m), [RepeatedSwap(day: "Upper A", from: bench, to: incline)])
    }

    func test_aRecordedSwap_yesNeverLeavesALiftTwiceInASession() throws {
        let m = try make()
        m.today.items[0].replacedExerciseId = bench
        previousSession(m).items[0].replacedExerciseId = bench
        add(incline, order: 2, to: m.later[0])
        let offer = try XCTUnwrap(offers(m).first)
        XCTAssertEqual(try SessionItemEditService.apply(offer.plan(in: m.block, context: m.ctx, now: at(12, 18, 19)), in: m.ctx).sessionsChanged, 1)
        XCTAssertEqual(names(m.later[0]), [bench, incline], "it had the new lift already")
        XCTAssertEqual(names(m.later[1]), [incline])
        for s in m.block.sessions { XCTAssertEqual(Set(names(s)).count, s.items.count, "\(names(s))") }
    }

    func test_oneSessionWithoutARecord_usesTheRecordedLift() throws {
        let m = try make()
        m.today.items[0].replacedExerciseId = bench
        m.later.forEach { $0.items[0].order = 2; add("cable_fly", order: 1, to: $0) }
        XCTAssertEqual(offers(m), [RepeatedSwap(day: "Upper A", from: bench, to: incline)])
    }

    func test_twoSessionsThatSwappedOutDifferentLifts_isNotAsked() throws {
        let m = try make()
        m.today.items[0].replacedExerciseId = bench
        previousSession(m).items[0].replacedExerciseId = "cable_fly"
        XCTAssertTrue(offers(m).isEmpty)
    }

    func test_theSessionScreensSwap_recordsTheFirstLift_andSwappingBackClearsIt() throws {
        let ctx = try context(), b = block(ctx)
        let s = session(ctx, b, at(12, 18, 5), item())
        try ctx.save()
        pin(at(12, 18, 17))
        let vm = SessionScreenViewModel(session: s)
        func swap(_ id: String) throws { vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == id }), context: ctx) }
        XCTAssertNil(s.items[0].replacedExerciseId)
        try swap("incline_dumbbell_press")
        XCTAssertEqual(s.items[0].replacedExerciseId, bench)
        try swap("dumbbell_fly")
        XCTAssertEqual(s.items[0].replacedExerciseId, bench, "still what the plan had")
        try swap(bench)
        XCTAssertNil(s.items[0].replacedExerciseId)
    }

    func test_replace_clearsTheRecord() throws {
        let m = try make()
        m.later[0].items[0].replacedExerciseId = "cable_fly"
        let offer = try XCTUnwrap(offers(m).first)
        try SessionItemEditService.apply(offer.plan(in: m.block, context: m.ctx, now: at(12, 18, 19)), in: m.ctx)
        XCTAssertNil(m.later[0].items[0].replacedExerciseId)
    }

    func test_theRecord_isInBackupsOnlyWhenSet_andSurvivesARestore() throws {
        let m = try make()
        func export() throws -> URL {
            let file = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: m.ctx)
            addTeardownBlock { try? FileManager.default.removeItem(at: file.url) }
            return file.url
        }
        XCTAssertFalse(try String(contentsOf: export(), encoding: .utf8).contains("replacedExerciseId"))
        m.today.items[0].replacedExerciseId = bench
        try m.ctx.save()
        let url = try export()
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("replacedExerciseId"))
        let other = try context()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: other.container, applyingDeviceSideEffects: false)
        XCTAssertEqual(try other.fetch(FetchDescriptor<SessionItem>()).compactMap(\.replacedExerciseId), [bench])
    }
}

// MARK: - Apply-forward waits for its backup

@MainActor
final class ApplyForwardBackupTests: SkipSessionTestCase {
    private struct NoBackup: Error {}

    private func make() throws -> (ctx: ModelContext, source: Session, later: Session) {
        let ctx = try context(), b = block(ctx)
        let source = session(ctx, b, at(12, 18, 5), item())
        let extra = item(id: "cable_fly"); extra.order = 2
        source.items.append(extra)
        let later = session(ctx, b, at(12, 25, 5), week: 2, item())
        later.date = Date().addingTimeInterval(7 * 86_400)
        try ctx.save()
        return (ctx, source, later)
    }

    private func settle(_ until: () -> Bool) async throws {
        for _ in 0..<200 where !until() { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    func test_aFailedBackup_writesNothing() async throws {
        let m = try make()
        let backupGuard = SeedBackupGuard(backup: { _ in .failure(NoBackup()) })
        ProgramPlanPropagationService.applyForwardAfterBackup(from: m.source, includeEdited: false, in: m.ctx, backupGuard: backupGuard)
        try await settle { backupGuard.failure != nil }
        XCTAssertNotNil(backupGuard.failure)
        XCTAssertEqual(m.later.items.count, 1)
        XCTAssertFalse(m.ctx.hasChanges)
    }

    func test_theBackupComesBeforeTheWrite() async throws {
        let m = try make()
        var itemsAtBackup: Int?
        let backupGuard = SeedBackupGuard(backup: { _ in itemsAtBackup = m.later.items.count; return .success(nil) })
        ProgramPlanPropagationService.applyForwardAfterBackup(from: m.source, includeEdited: false, in: m.ctx, backupGuard: backupGuard)
        try await settle { m.later.items.count == 2 }
        XCTAssertEqual(itemsAtBackup, 1)
        XCTAssertEqual(m.later.items.count, 2)
    }
}

// MARK: - What a change leaves out

/// Three "Upper A" sessions still ahead; the middle one was edited by hand.
@MainActor
final class LeftOutSessionTests: SkipSessionTestCase {
    private func make() throws -> (ctx: ModelContext, block: MesoBlock, source: Session, later: [Session]) {
        let ctx = try context(), b = block(ctx)
        let source = session(ctx, b, at(12, 18, 5), item(100))
        let later = [at(12, 25, 5), at(12, 32, 5)].enumerated().map { session(ctx, b, $1, week: 2 + $0, item(100)) }
        for (n, s) in ([source] + later).enumerated() { s.programIndex = n }
        later[0].items[0].planEdited = true
        later[0].items[0].plannedLoadsBySet = [135, 135, 135]
        try ctx.save()
        pin(at(12, 18, 18))
        return (ctx, b, source, later)
    }

    private func change(_ b: MesoBlock, includeEdited: Bool = false) -> SessionItemEditService.ChangePlan {
        SessionItemEditService.planChangePrescription(meso: b, dayLabel: "Upper A", exerciseId: "bench_press",
                                                      change: PrescriptionChange(repRange: 10...12), includeEdited: includeEdited, now: at(12, 18, 18))
    }

    func test_changePrescription_namesTheEditedSession() throws {
        let m = try make()
        let plan = change(m.block)
        XCTAssertEqual(plan.targets.count, 2)
        XCTAssertTrue(ChangePrescriptionModel.needsConfirmation(plan))
        let day = at(12, 25).formatted(.dateTime.month(.abbreviated).day())
        XCTAssertTrue(ChangePrescriptionModel.confirmationMessage(plan).contains("Skipped 1: \(day), edited by you"))
    }

    func test_changePrescription_includeIt_changesTheEditedSessionToo() throws {
        let m = try make()
        let plan = change(m.block, includeEdited: true)
        XCTAssertEqual(plan.targets.count, 3)
        XCTAssertEqual(try SessionItemEditService.applyChange(plan, in: m.ctx).sessionsChanged, 3)
        XCTAssertEqual(m.later[0].items[0].repMin, 10)
        XCTAssertEqual(m.later[0].items[0].plannedLoadsBySet, [135, 135, 135], "the hand-set load stays")
        XCTAssertTrue(m.later[0].items[0].planEdited, "and so does its protection from carry-forward")
    }

    func test_changePrescription_aStartedEditedSession_isNotOfferedForInclusion() throws {
        let m = try make()
        m.later[0].items[0].actualReps = [8, 0, 0]
        XCTAssertEqual(change(m.block).editedSkipped, 0)
        XCTAssertEqual(change(m.block, includeEdited: true).targets.count, 2)
    }

    func test_applyForward_namesTheEditedSession_andIncludeItChangesIt() throws {
        let m = try make()
        m.source.items[0].repMin = 10; m.source.items[0].repMax = 12
        let skips = ProgramPlanPropagationService.skips(from: m.source, in: m.ctx, now: at(12, 18, 18))
        XCTAssertEqual(skips.map(\.reason), [SkippedSessions.editedByYou])
        XCTAssertEqual(skips.map(\.date), [m.later[0].date])

        ProgramPlanPropagationService.applyPlanEditsForward(from: m.source, in: m.ctx, now: at(12, 18, 18))
        XCTAssertEqual(m.later.map { $0.items[0].repMin }, [6, 10], "control: left as it is")
        ProgramPlanPropagationService.applyPlanEditsForward(from: m.source, in: m.ctx, includeEdited: true, now: at(12, 18, 18))
        XCTAssertEqual(m.later.map { $0.items[0].repMin }, [10, 10])
    }

    func test_otherReasons_areNamed_oneLineEach_theEditedOnesFirst() {
        let day = { self.at(12, $0).formatted(.dateTime.month(.abbreviated).day()) }
        XCTAssertEqual(SkippedSessions.lines([(at(12, 20), "deload week"), (at(12, 27), "edited by you"), (at(12, 13), "edited by you")]),
                       ["Skipped 2: \(day(13)), \(day(27)), edited by you", "Skipped 1: \(day(20)), deload week"])
    }
}
