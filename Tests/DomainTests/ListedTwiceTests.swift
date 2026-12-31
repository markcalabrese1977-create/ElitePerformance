import XCTest
import SwiftData
@testable import ElitePerformance

/// A lift listed twice in one session: each row keeps what is done on it.
@MainActor
class ListedTwiceTestCase: SkipSessionTestCase {

    struct Twice {
        let ctx: ModelContext, block: MesoBlock, today: Session, next: Session
        var a: SessionItem { today.items.min { $0.order < $1.order }! }
        var b: SessionItem { today.items.max { $0.order < $1.order }! }
        func nextRows() -> [SessionItem] { next.items.sorted { $0.order < $1.order } }
    }

    /// Today and a week from now, each with the lift once per entry of `loads` (planned loads differ, so the rows can be told apart).
    func twice(id: String = "bench_press", loads: [Double] = [100, 50], nextLoads: [Double]? = nil) throws -> Twice {
        let ctx = try context(), b = block(ctx, start: at(12, 11))
        func rows(_ s: Session, _ loads: [Double]) {
            for (i, load) in loads.enumerated().dropFirst() {
                let extra = item(load, id: id); extra.order = i + 1
                s.items.append(extra)
            }
        }
        let today = session(ctx, b, at(12, 18, 5), week: 2, item(loads[0], id: id))
        rows(today, loads)
        let next = session(ctx, b, at(12, 25, 5), week: 3, item((nextLoads ?? loads)[0], id: id))
        rows(next, nextLoads ?? loads)
        try ctx.save()
        SessionScreenViewModel.clock = { [now = at(12, 18, 6)] in now }
        return Twice(ctx: ctx, block: b, today: today, next: next)
    }

    func row(_ vm: SessionScreenViewModel, of item: SessionItem) -> UISessionExercise {
        vm.exercises.first { $0.itemID == item.id }!
    }

    func log(_ vm: SessionScreenViewModel, _ item: SessionItem, set: Int, load: Double, reps: Int, _ ctx: ModelContext) {
        let id = row(vm, of: item).id
        vm.updateActualLoad(exerciseID: id, setIndex: set, text: LoadFormatter.number(load))
        vm.updateActualReps(exerciseID: id, setIndex: set, text: "\(reps)")
        vm.updateActualRIR(exerciseID: id, setIndex: set, text: "2")
        vm.handleSetLogged(exerciseID: id, setIndex: set, context: ctx)
    }
}

// MARK: - Writes go to the row that was tapped

@MainActor
final class ListedTwiceWriteTests: ListedTwiceTestCase {

    /// Two cards with one id would send every tap on the second to the first.
    func test_eachCardHasItsOwnIdentity() throws {
        let f = try twice()
        let vm = SessionScreenViewModel(session: f.today)
        XCTAssertEqual(Set(vm.exercises.map(\.id)).count, 2)
    }

    /// Each row in turn is the one tapped: whichever row a lookup by lift would find, one of the two passes shows it.
    func test_logging_storesTheSetOnTheTappedRowOnly() throws {
        for tapped in 0...1 {
            let f = try twice()
            let vm = SessionScreenViewModel(session: f.today)
            let mine = tapped == 0 ? f.a : f.b, other = tapped == 0 ? f.b : f.a
            log(vm, mine, set: 1, load: 135, reps: 8, f.ctx)
            XCTAssertEqual(mine.actualLoads.first, 135, "row \(tapped)")
            XCTAssertEqual(mine.actualReps.first, 8, "row \(tapped)")
            XCTAssertFalse(other.actualReps.contains { $0 > 0 }, "row \(tapped): the other row has no reps")
            XCTAssertFalse(other.actualLoads.contains { $0 > 0 }, "row \(tapped): the other row has no load")
        }
    }

    func test_logging_aBodyweightLiftListedTwice() throws {
        for tapped in 0...1 {
            let f = try twice(id: "hanging_knee_raise", loads: [0, 0])
            let vm = SessionScreenViewModel(session: f.today)
            let mine = tapped == 0 ? f.a : f.b, other = tapped == 0 ? f.b : f.a
            log(vm, mine, set: 1, load: 0, reps: 12, f.ctx)
            XCTAssertEqual(mine.actualReps.first, 12, "row \(tapped)")
            XCTAssertFalse(other.actualReps.contains { $0 > 0 }, "row \(tapped)")
        }
    }

    func test_theCardsCoachLine_isWorkedOutForThatCard() throws {
        for tapped in 0...1 {
            let f = try twice()
            let vm = SessionScreenViewModel(session: f.today)
            let mine = tapped == 0 ? f.a : f.b, other = tapped == 0 ? f.b : f.a
            for set in 1...3 { log(vm, mine, set: set, load: mine.suggestedLoad, reps: 8, f.ctx) }
            let expected = SessionScreenViewModel.coachLine(for: mine, in: f.today, context: f.ctx)
            XCTAssertFalse(expected.isEmpty)
            XCTAssertEqual(row(vm, of: mine).coachMessage, expected, "row \(tapped)")
            XCTAssertNil(other.coachNote, "row \(tapped)")
        }
    }

    func test_theRecap_readsEachRowsOwnSets() throws {
        let f = try twice()
        let vm = SessionScreenViewModel(session: f.today)
        for set in 1...3 { log(vm, f.a, set: set, load: 135, reps: 8, f.ctx) }
        for set in 1...3 { log(vm, f.b, set: set, load: 65, reps: 12, f.ctx) }
        let recap = vm.buildRecap(using: f.ctx)
        XCTAssertEqual(recap.exercises.count, 2)
        XCTAssertTrue(recap.exercises[0].sessionItem === f.a)
        XCTAssertTrue(recap.exercises[1].sessionItem === f.b)
        XCTAssertGreaterThan(try XCTUnwrap(recap.exercises[0].topE1RM), try XCTUnwrap(recap.exercises[1].topE1RM))
    }

    func test_vsLastTime_hasALineForEachRow_pairedByPosition() throws {
        let f = try twice()
        let vm = SessionScreenViewModel(session: f.today)
        for (item, load) in [(f.a, 135.0), (f.b, 65.0)] { for set in 1...3 { log(vm, item, set: set, load: load, reps: 8, f.ctx) } }
        try vm.finish(using: f.ctx)
        SessionScreenViewModel.clock = { [now = at(12, 25, 6)] in now }
        let later = SessionScreenViewModel(session: f.next)
        let rows = f.nextRows()
        for (item, load) in [(rows[0], 145.0), (rows[1], 60.0)] { for set in 1...3 { log(later, item, set: set, load: load, reps: 8, f.ctx) } }
        let c = try XCTUnwrap(SessionRecapComparison.make(for: f.next, allSessions: try f.ctx.fetch(FetchDescriptor<Session>())))
        XCTAssertEqual(c.lines.count, 2)
        XCTAssertEqual(Set(c.lines.map(\.id)).count, 2, "each line has its own identity")
        XCTAssertEqual(c.lines.map(\.delta), ["10 lb heavier · same reps", "5 lb lighter · same reps"])
        XCTAssertEqual(c.matchedLastReps, 48)
    }

    /// Skip, the note and a typed draft.
    func test_skipEditorsAndDrafts_touchTheTappedRowOnly() throws {
        for tapped in 0...1 {
            let f = try twice()
            let vm = SessionScreenViewModel(session: f.today)
            let mine = tapped == 0 ? f.a : f.b, other = tapped == 0 ? f.b : f.a
            let id = row(vm, of: mine).id
            vm.skipSet(exerciseID: id, setIndex: 1, context: f.ctx)
            vm.setSessionNote(exerciseID: id, text: "left side", context: f.ctx)
            vm.updateActualReps(exerciseID: id, setIndex: 2, text: "7")
            vm.flushDrafts()
            XCTAssertEqual(mine.restPausePatternsBySet.first, "SKIP", "row \(tapped)")
            XCTAssertEqual(mine.sessionNote, "left side")
            XCTAssertNotNil(mine.setDrafts)
            XCTAssertNotEqual(other.restPausePatternsBySet.first, "SKIP")
            XCTAssertNil(other.sessionNote)
            XCTAssertNil(other.setDrafts)
        }
    }
}

// MARK: - Carry-forward pairs rows by position

@MainActor
final class ListedTwiceCarryForwardTests: ListedTwiceTestCase {

    private func finish(_ f: Twice, _ work: [(SessionItem, Double)]) throws {
        let vm = SessionScreenViewModel(session: f.today)
        for (item, load) in work { for set in 1...3 { log(vm, item, set: set, load: load, reps: 8, f.ctx) } }
        try vm.finish(using: f.ctx)
    }

    /// What a session holding the lift once, at `planned`, hands to next week after three sets at `load`.
    private func alone(planned: Double, load: Double) throws -> Double {
        let f = try twice(loads: [planned])
        try finish(f, [(f.a, load)])
        return f.nextRows()[0].suggestedLoad
    }

    func test_eachRowIsWrittenFromItsOwnPosition() throws {
        let first = try alone(planned: 100, load: 110), second = try alone(planned: 50, load: 40)
        XCTAssertNotEqual(first, second)
        // Both finishing orders: a lookup by lift would give one of the targets the other row's result.
        let f = try twice()
        try finish(f, [(f.b, 40), (f.a, 110)])
        XCTAssertEqual(f.nextRows().map(\.suggestedLoad), [first, second])
        XCTAssertEqual(f.nextRows().map(\.plannedLoadsBySet), [[first, first, first], [second, second, second]])
    }

    func test_nextWeekWithOneRow_takesTheFirstRowsResult() throws {
        let first = try alone(planned: 100, load: 110)
        let f = try twice(nextLoads: [100])
        try finish(f, [(f.a, 110), (f.b, 40)])
        XCTAssertEqual(f.nextRows().map(\.suggestedLoad), [first])
    }

    func test_theTargetOfEachRow() throws {
        let f = try twice()
        let all = try f.ctx.fetch(FetchDescriptor<Session>())
        XCTAssertTrue(PlanMemoryEngine.nextTargetItem(for: f.a, after: f.today, in: all) === f.nextRows()[0])
        XCTAssertTrue(PlanMemoryEngine.nextTargetItem(for: f.b, after: f.today, in: all) === f.nextRows()[1])
    }

    /// The next week lists the lift once: the second row has nowhere to go, and does not pass on to the week after.
    func test_theSecondRow_doesNotSkipPastAWeekWithOneRow() throws {
        let f = try twice(nextLoads: [100])
        let after = session(f.ctx, f.block, at(13, 1, 5), week: 4, item(100))
        let extra = item(50); extra.order = 2; after.items.append(extra)
        try f.ctx.save()
        let all = try f.ctx.fetch(FetchDescriptor<Session>())
        XCTAssertNil(PlanMemoryEngine.nextTargetItem(for: f.b, after: f.today, in: all))
    }

    /// A row that finishes short is held, not written by carry-forward; the hold is read from that row's own sets.
    func test_aShortSecondRow_holdsItsOwnLoad() throws {
        let f = try twice(nextLoads: [0, 0])
        let vm = SessionScreenViewModel(session: f.today)
        for set in 1...3 { log(vm, f.a, set: set, load: 110, reps: 8, f.ctx) }
        log(vm, f.b, set: 1, load: 40, reps: 8, f.ctx)
        for set in 2...3 { vm.skipSet(exerciseID: row(vm, of: f.b).id, setIndex: set, context: f.ctx) }
        try vm.finish(using: f.ctx)
        XCTAssertEqual(f.nextRows()[1].suggestedLoad, 40)
    }
}

// MARK: - Replace and Swap act on the row chosen

@MainActor
final class ListedTwiceReplaceTests: ListedTwiceTestCase {

    private var other: CatalogExercise {
        ExerciseCatalog.all.first { $0.id != "bench_press" && !ExerciseCatalog.isBodyweight(exerciseId: $0.id) }!
    }

    private func replace(_ item: SessionItem, _ f: Twice, _ scope: ReplaceScopeChoice) throws {
        let model = ReplaceExerciseModel(session: f.today, item: item, replacementId: other.id, context: f.ctx, now: at(12, 18, 6))
        let plan = try XCTUnwrap(model.plan(for: scope))
        guard case .success = model.apply(plan) else { return XCTFail("Replace failed") }
    }

    private func ids(_ s: Session) -> [String] { s.items.sorted { $0.order < $1.order }.map(\.exerciseId) }

    func test_replaceThisSession_changesTheChosenRowOnly() throws {
        for chosen in 0...1 {
            let f = try twice()
            try replace(chosen == 0 ? f.a : f.b, f, .thisSession)
            let expected = chosen == 0 ? [other.id, "bench_press"] : ["bench_press", other.id]
            XCTAssertEqual(ids(f.today), expected, "row \(chosen)")
            XCTAssertEqual(ids(f.next), ["bench_press", "bench_press"])
        }
    }

    func test_replaceAllRemaining_changesTheRowAtThatPositionInEach() throws {
        for chosen in 0...1 {
            let f = try twice()
            try replace(chosen == 0 ? f.a : f.b, f, .allRemaining)
            let expected = chosen == 0 ? [other.id, "bench_press"] : ["bench_press", other.id]
            XCTAssertEqual(ids(f.today), expected, "row \(chosen)")
            XCTAssertEqual(ids(f.next), expected, "row \(chosen)")
        }
    }

    func test_replacingTheSecondRow_leavesASessionThatListsTheLiftOnce() throws {
        let f = try twice(nextLoads: [100])
        try replace(f.b, f, .allRemaining)
        XCTAssertEqual(ids(f.today), ["bench_press", other.id])
        XCTAssertEqual(ids(f.next), ["bench_press"])
    }

    func test_swap_changesTheTappedCardOnly() throws {
        for tapped in 0...1 {
            let f = try twice()
            let vm = SessionScreenViewModel(session: f.today)
            let mine = tapped == 0 ? f.a : f.b
            let index = try XCTUnwrap(vm.exercises.firstIndex { $0.itemID == mine.id })
            vm.swapExercise(at: index, with: other, context: f.ctx)
            XCTAssertEqual(ids(f.today), tapped == 0 ? [other.id, "bench_press"] : ["bench_press", other.id])
        }
    }

    /// "Use Y from now on?" after the second row was swapped twice running changes the second row.
    func test_useFromNowOn_changesTheRowThatWasSwapped() throws {
        let f = try twice()
        let before = session(f.ctx, f.block, at(12, 11, 18), item(100), status: .completed)
        let extra = item(50); extra.order = 2; before.items.append(extra)
        for s in [before, f.today] {
            let second = s.items.max { $0.order < $1.order }!
            second.exerciseId = other.id; second.replacedExerciseId = "bench_press"
            for i in s.items { done(i, reps: 8) }
            s.status = .completed; s.completedAt = s.date
        }
        try f.ctx.save()
        let offer = try XCTUnwrap(RepeatedSwap.offers(after: f.today, context: f.ctx, now: at(12, 18, 6)).first)
        let plan = offer.plan(in: f.block, context: f.ctx, now: at(12, 18, 6))
        XCTAssertEqual(plan.targets.count, 1)
        XCTAssertTrue(plan.targets.first?.item === f.nextRows()[1])
    }
}

// MARK: - History shows every row

@MainActor
final class ListedTwiceHistoryTests: ListedTwiceTestCase {

    private func logged(_ f: Twice) throws {
        let vm = SessionScreenViewModel(session: f.today)
        for set in 1...3 { log(vm, f.a, set: set, load: 135, reps: 8, f.ctx) }
        for set in 1...3 { log(vm, f.b, set: set, load: 65, reps: 12, f.ctx) }
        try vm.finish(using: f.ctx)
    }

    func test_theLiftsHistory_listsTheSetsOfBothRows() throws {
        let f = try twice()
        try logged(f)
        let vm = SessionScreenViewModel(session: f.today)
        let found = try XCTUnwrap(ExerciseHistorySheet.executed(of: "bench_press", named: "Bench Press", in: vm.exercises))
        XCTAssertEqual(found.sets.map { $0.actualLoad }, [135, 135, 135, 65, 65, 65])
    }

    func test_theSessionsDetail_listsBothRows() throws {
        let f = try twice()
        try logged(f)
        let items = ExerciseSessionDetailView.items(of: "bench_press", in: f.today)
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.first === f.a && items.last === f.b)
    }
}
