import XCTest
import SwiftData
@testable import ElitePerformance

/// A Flexible block is followed in program order, whatever the dates. Blocks as in `StillAheadTestCase`: Upper A done Dec 7, then
/// unstarted on Dec 14 (`first`), 21 (`second`) and 28 (`next`).
@MainActor
class FlexibleOrderTestCase: StillAheadTestCase {
    /// Finishes `s` on `day` (completion overwrites its date), 8 reps at 100.
    func finish(_ s: Session, on day: Int, in ctx: ModelContext) throws {
        done(s.items[0], reps: 8)
        s.items[0].suggestedLoad = 100; s.items[0].plannedLoadsBySet = [100, 100, 100]
        s.status = .completed; s.date = at(12, day, 12); s.completedAt = s.date
        try ctx.save()
    }

    func empty(_ sessions: Session...) {
        for s in sessions { s.items[0].suggestedLoad = 0; s.items[0].plannedLoadsBySet = [0, 0, 0] }
    }

    func target(_ source: Session, in ctx: ModelContext) throws -> Session? {
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let item = PlanMemoryEngine.nextTargetItem(for: source.items[0], after: source, in: all)
        return all.first { s in s.items.contains { $0 === item } }
    }
}

@MainActor
final class FlexibleCarryForwardTests: FlexibleOrderTestCase {

    func test_aLateFinish_carriesToTheNextSessionInProgramOrder() throws {
        for (style, wrote) in [(ScheduleStyle.fixed, [false, true]), (.flexible, [true, false])] {
            let b = try make(style)
            empty(b.second, b.next)
            try finish(b.first, on: 22, in: b.ctx)                 // after Dec 21's date
            PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.first, now: at(12, 22, 13))
            XCTAssertEqual([b.second, b.next].map { $0.items[0].suggestedLoad > 0 }, wrote, "\(style)")
        }
    }

    func test_aFinishDatedAfterEverySession_stillCarries_onFlexible() throws {
        let b = try make(.flexible)
        empty(b.second, b.next)
        try finish(b.first, on: 30, in: b.ctx)
        PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.first, now: at(12, 30, 13))
        XCTAssertGreaterThan(b.second.items[0].suggestedLoad, 0)
        XCTAssertEqual(b.next.items[0].suggestedLoad, 0)
    }

    func test_theWaveLetterStillApplies() throws {
        let b = try make(.flexible, wave: "a")
        b.second.items[0].waveRaw = "b"
        try finish(b.first, on: 30, in: b.ctx)
        XCTAssertTrue(try target(b.first, in: b.ctx) === b.next)
    }

    func test_aSkippedSession_isPassedOver_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.second.skippedAt = now
            try finish(b.first, on: 22, in: b.ctx)
            XCTAssertTrue(try target(b.first, in: b.ctx) === b.next, "\(style)")
        }
    }

    func test_aStartedOrDoneSession_isPassedOver_onFlexible() throws {
        let b = try make(.flexible)
        try finish(b.second, on: 15, in: b.ctx)                    // week 3 done before week 2
        try finish(b.first, on: 22, in: b.ctx)
        XCTAssertTrue(try target(b.first, in: b.ctx) === b.next)
    }

    func test_anAddedSession_keepsItsDate() throws {
        let b = try make(.flexible)
        let early = try added(b, day: 16), later = try added(b, day: 24)
        try finish(b.first, on: 22, in: b.ctx)
        XCTAssertTrue(try target(b.first, in: b.ctx) === b.second, "Dec 16's added session is dated before the finish")
        XCTAssertTrue(try target(early, in: b.ctx) === b.second, "an added source goes by date, as on Fixed days")
        b.second.skippedAt = now
        XCTAssertTrue(try target(b.first, in: b.ctx) === later, "Dec 24's comes before Dec 28")
    }

    func test_theCoachLine_readsTheNextWeek_inProgramOrder() throws {
        let b = try make(.flexible, wave: "a")
        b.second.items[0].waveRaw = "b"
        try finish(b.first, on: 30, in: b.ctx)
        let all = try b.ctx.fetch(FetchDescriptor<Session>())
        let landing = PlanMemoryEngine.landing(for: b.first.items[0], in: b.first, target: b.next.items[0], allSessions: all)
        XCTAssertEqual(landing?.nextWeekLetter, "b")
    }
}

@MainActor
final class FlexiblePredecessorTests: FlexibleOrderTestCase {

    private func writes(_ b: Block) -> [Int: Double] {
        let changes = PlaceholderRefresh.plan(in: b.ctx, now: now).filter { !$0.noteOnly }
        return Dictionary(uniqueKeysWithValues: changes.map { ($0.session.weekIndex, $0.newLoad) })
    }

    /// Finishes `s` on `day` with one of its three sets at `load`.
    private func short(_ s: Session, on day: Int, load: Double, _ ctx: ModelContext) throws {
        s.items[0].actualReps = [8, 0, 0]; s.items[0].actualLoads = [load, 0, 0]; s.items[0].actualRIRs = [2] + RIREntry.unsetArray(count: 2)
        s.items[0].isCompleted = true
        s.status = .completed; s.date = at(12, day, 12); s.completedAt = s.date
        try ctx.save()
    }

    func test_aSessionFinishedLate_isStillTheOneBeforeTheNext() throws {
        for (style, expected) in [(ScheduleStyle.fixed, [4: 120.0]), (.flexible, [3: 120])] {
            let b = try make(style)
            try short(b.first, on: 22, load: 120, b.ctx)           // week 2, dated after week 3's; Fixed days reads week 3 as missed
            XCTAssertEqual(writes(b), expected, "\(style)")
        }
    }

    func test_aLaterSessionDoneEarly_isNotTheOneBefore() throws {
        let b = try make(.flexible)
        try short(b.next, on: 13, load: 130, b.ctx)                // week 4, dated before week 2's session
        XCTAssertEqual(writes(b)[2], 110, "week 2 follows week 1")
    }

    func test_anAddedSessionBetween_countsByItsDate() throws {
        let b = try make(.flexible)
        try short(try added(b, day: 16), on: 16, load: 120, b.ctx)
        XCTAssertEqual(writes(b)[3], 120)
    }
}

@MainActor
final class FlexibleAddForwardTests: FlexibleOrderTestCase {

    private let lift = "incline_db_press"

    /// Adds a lift to `source` and carries it forward; returns the weeks of the other sessions that got it.
    private func reached(_ source: Session, _ b: Block) throws -> [Int] {
        let item = item(50, id: lift); item.order = 2
        source.items.append(item)
        try b.ctx.save()
        SessionScreenViewModel(session: source).propagateAddedExerciseForward(exerciseId: lift, context: b.ctx)
        return try b.ctx.fetch(FetchDescriptor<Session>())
            .filter { $0 !== source && $0.items.contains { $0.exerciseId == lift } }.map(\.weekIndex).sorted()
    }

    func test_addingForward_followsProgramOrder() throws {
        for (style, weeks) in [(ScheduleStyle.fixed, [4]), (.flexible, [3, 4])] {
            let b = try make(style)
            b.first.date = at(12, 22, 12)                          // week 2 trained after week 3's date
            XCTAssertEqual(try reached(b.first, b), weeks, "\(style)")
        }
    }

    func test_aLaterSessionsAdd_doesNotReachAnEarlierWeek() throws {
        let b = try make(.flexible)
        b.first.date = at(12, 23, 12)                              // week 2, not yet done, dated after week 3
        XCTAssertEqual(try reached(b.second, b), [4])
    }

    func test_skippedAndAddedSessions_goByDate_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now                                // week 2, dated Dec 14
            b.second.date = at(12, 10, 12)                         // week 3 trained early
            _ = try added(b, day: 25)                              // week 2 by its label, dated after it
            XCTAssertEqual(try reached(b.second, b), [2, 2, 4], "\(style)")
        }
    }
}

@MainActor
final class FlexibleUnitRoundingTests: FlexibleOrderTestCase {

    private func rounded(_ b: Block) -> [Int] {
        SessionItemEditService.planRoundToUnit(meso: b.meso, unit: .kg, increment: 2.5, profile: nil, now: now)
            .targets.map { cal.component(.day, from: $0.date) }.sorted()
    }

    func test_roundingAfterAUnitSwitch_reachesPastDatedUnstartedSessions_onlyWhenFlexible() throws {
        for (style, days) in [(ScheduleStyle.fixed, [28]), (.flexible, [21, 28])] {
            XCTAssertEqual(rounded(try make(style)), days, "\(style): Dec 14 has no load to round")
        }
    }

    func test_pastSkippedAndAddedSessions_areLeftAloneInBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.second.skippedAt = now
            _ = try added(b)
            XCTAssertEqual(rounded(b), [28], "\(style)")
        }
    }
}

@MainActor
final class FlexibleInsertDeloadTests: FlexibleOrderTestCase {

    func test_onlyWeeksFromTheNextUnstartedSessionOnward_areOffered() throws {
        for (style, weeks) in [(ScheduleStyle.fixed, [4]), (.flexible, [4])] {
            let b = try make(style)
            try finish(b.second, on: 21, in: b.ctx)                // week 3 done, week 2 not
            XCTAssertEqual(SessionItemEditService.eligibleDeloadWeeks(meso: b.meso, now: now), weeks, "\(style)")
            let plan = SessionItemEditService.planInsertDeloadWeek(meso: b.meso, context: b.ctx, now: now)
            XCTAssertNil(plan.refusal, "\(style): the first week offered is one the insert takes")
            XCTAssertEqual(plan.weekIndex, 4, "\(style)")
        }
    }
}
