import XCTest
import SwiftData
@testable import ElitePerformance

/// A Fri / Mon / Tue / Wed / Thu block from Fri Dec 11 2026, "Day 0" ... "Day 4" each week.
@MainActor
class BlockRescheduleTestCase: SkipSessionTestCase {
    let offsets = [0, 3, 4, 5, 6]

    override func setUp() async throws {
        try await super.setUp()
        let scheduled = MesoLifecycle.scheduledStartDate
        MesoLifecycle.clearScheduledNextMeso()
        addTeardownBlock { @MainActor in
            MesoLifecycle.clearScheduledNextMeso()
            if let scheduled { MesoLifecycle.scheduleNextMeso(on: scheduled) }
        }
    }

    func program(_ ctx: ModelContext, weeks: Int = 3) -> (MesoBlock, [Session]) {
        let b = block(ctx); b.dayGaps = [3, 1, 1, 1, 1]
        var all: [Session] = []
        for w in 0..<weeks {
            for (n, d) in offsets.enumerated() {
                let s = session(ctx, b, at(12, 11 + 7 * w + d), week: w + 1, label: "Day \(n)", item()); s.programIndex = all.count + 1
                all.append(s)
            }
        }
        return (b, all)
    }

    func days(_ s: [Session]) -> [String] { s.map { d($0.date) } }
    func d(_ x: Date) -> String { let c = cal.dateComponents([.month, .day], from: x); return "\(c.month!)/\(c.day!)" }
    func new(_ p: BlockReschedule.Plan) -> [String] { p.moves.map { d($0.newDate) } }
}

@MainActor
final class BlockShiftTests: BlockRescheduleTestCase {

    func test_theSessionAndEveryLaterOne_move_andNothingElseDoes() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2)
        s[0].status = .completed
        s[2].skippedAt = at(12, 15); s[3].status = .inProgress                         // Tue Dec 15 skipped, Wed Dec 16 under way
        let extra = session(ctx, b, at(12, 19), week: 1, label: "Athletic", item())     // added by the lifter: it moves too
        s[6].plannedDate = nil                                                          // an unknown planned day stays unknown
        try ctx.save()
        let loads = s.map { $0.items[0].plannedLoadsBySet }, before = days(s)
        let p = BlockReschedule.planShift(s[4], days: 2, context: ctx, now: at(12, 16, 9))
        XCTAssertNil(p.refusal); XCTAssertTrue(p.moves[0].session === s[4])
        XCTAssertEqual(p.moves.map { "\($0.session.dayLabel!) \(d($0.oldDate))>\(d($0.newDate))" },
                       ["Day 4 12/17>12/19", "Day 0 12/18>12/20", "Athletic 12/19>12/21", "Day 1 12/21>12/23", "Day 2 12/22>12/24", "Day 3 12/23>12/25", "Day 4 12/24>12/26"])
        XCTAssertEqual([p.endBefore, p.endAfter].map { d($0!) }, ["12/24", "12/26"])
        XCTAssertEqual(days(s), before, "a preview writes nothing"); XCTAssertFalse(ctx.hasChanges)

        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 7)
        XCTAssertEqual(days(s), ["12/11", "12/14", "12/15", "12/16", "12/19", "12/20", "12/23", "12/24", "12/25", "12/26"])
        XCTAssertEqual(d(extra.date), "12/21")
        XCTAssertEqual(d(s[5].plannedDate!), "12/20"); XCTAssertNil(s[6].plannedDate)
        XCTAssertEqual(s.map(\.weekIndex), [1, 1, 1, 1, 1, 2, 2, 2, 2, 2]); XCTAssertEqual(s.map(\.programIndex), (1...10).map { $0 })
        XCTAssertEqual(s.map { $0.items[0].plannedLoadsBySet }, loads); XCTAssertFalse(ctx.hasChanges, "saved")
    }

    func test_theLongestRun_countsDaysTrained_andStopsAtAMissedOne() throws {
        let ctx = try context(); let (_, s) = program(ctx, weeks: 2)
        for i in 0..<4 { s[i].status = .completed }                                     // Fri, Mon, Tue, Wed done; Thu Dec 17 and Fri Dec 18 next
        let p = BlockReschedule.planShift(s[4], days: 1, context: ctx, now: at(12, 17, 9))
        XCTAssertEqual(p.longestRunBefore, .init(days: 5, first: at(12, 14), last: at(12, 18)), "three days trained, then two planned")
        XCTAssertEqual(p.longestRunAfter, .init(days: 4, first: at(12, 22), last: at(12, 25)))
        s[3].status = .planned                                                          // Wed Dec 16 missed: the run starts after it
        XCTAssertEqual(BlockReschedule.planShift(s[4], days: 1, context: ctx, now: at(12, 17, 9)).longestRunBefore, .init(days: 4, first: at(12, 21), last: at(12, 24)))
    }

    func test_whatItRefuses() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2); let now = at(12, 16, 9)
        s[0].status = .completed; s[3].status = .inProgress
        func why(_ x: Session, _ n: Int) -> BlockReschedule.Refusal? { BlockReschedule.planShift(x, days: n, context: ctx, now: now).refusal }
        XCTAssertEqual(why(s[0], 1), .notMovable); XCTAssertEqual(why(s[3], 1), .notMovable)
        s[5].skippedAt = now; XCTAssertEqual(why(s[5], 1), .notMovable); s[5].skippedAt = nil
        XCTAssertEqual(why(s[4], 0), .notLater); XCTAssertEqual(why(s[4], -1), .notLater)
        XCTAssertEqual(why(s[1], 1), .targetInPast, "Mon Dec 14 to Tue Dec 15, and today is the 16th")
        XCTAssertEqual(why(s[1], 2), .dayTaken(day: at(12, 16), occupant: "Day 3"), "the session under way holds today")
        let other = MesoBlock(name: "Other", startDate: at(12, 1), status: .archived); ctx.insert(other)
        session(ctx, other, at(12, 28), label: "Old", item(), status: .completed)
        XCTAssertEqual(why(s[4], 4), .dayTaken(day: at(12, 28), occupant: "Old"))
        XCTAssertNil(why(s[4], 1))
        XCTAssertThrowsError(try BlockReschedule.apply(BlockReschedule.planShift(s[4], days: 4, context: ctx, now: now), in: ctx))
        XCTAssertEqual(b.sessions.map(\.date).max(), at(12, 24)); XCTAssertFalse(s.contains { $0.plannedDate != $0.date && $0.plannedDate != nil })
    }

    func test_aScheduledNextBlock_refusesASessionOnOrAfterItsStart() throws {
        let ctx = try context(); let (_, s) = program(ctx, weeks: 2); let now = at(12, 16, 9)       // the last session is Thu Dec 24
        let draft = MesoBlock(name: "Next", startDate: at(12, 26), status: .draft); ctx.insert(draft)
        let first = session(ctx, draft, at(12, 26), item()); first.programIndex = 1; try ctx.save()
        XCTAssertNil(BlockReschedule.planShift(s[4], days: 1, context: ctx, now: now).refusal, "Dec 25, the day before")
        let p = BlockReschedule.planShift(s[4], days: 2, context: ctx, now: now)
        XCTAssertEqual(p.refusal, .nextBlockStarts(day: at(12, 26), start: at(12, 26)))
        XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx)) { XCTAssertEqual($0 as? BlockReschedule.RescheduleError, .refused(.nextBlockStarts(day: at(12, 26), start: at(12, 26)))) }
        XCTAssertEqual(d(s[9].date), "12/24")
        // The same for a start date without a block yet, unless that date has passed.
        ctx.delete(first); ctx.delete(draft); try ctx.save()
        MesoLifecycle.scheduleNextMeso(on: at(12, 25))
        XCTAssertEqual(BlockReschedule.planShift(s[4], days: 1, context: ctx, now: now).refusal, .nextBlockStarts(day: at(12, 25), start: at(12, 25)))
        MesoLifecycle.scheduleNextMeso(on: at(12, 15))
        XCTAssertNil(BlockReschedule.planShift(s[4], days: 1, context: ctx, now: now).refusal)
    }

    func test_aFailure_putsEveryDateBack_andAnOutdatedPreviewWritesNothing() throws {
        let ctx = try context(); let (_, s) = program(ctx, weeks: 2); try ctx.save()
        let p = BlockReschedule.planShift(s[4], days: 1, context: ctx, now: at(12, 16, 9)), before = days(s), planned = s.map(\.plannedDate)
        for hooks in [SessionItemEditService.ApplyHooks(forceVerificationFailure: true), .init(forceSaveFailure: true)] {
            XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx, hooks: hooks))
            XCTAssertEqual(days(s), before); XCTAssertEqual(s.map(\.plannedDate), planned); XCTAssertFalse(ctx.hasChanges)
        }
        s[9].skippedAt = at(12, 16); try ctx.save()
        XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx)) { XCTAssertEqual($0 as? BlockReschedule.RescheduleError, .planStale) }
        XCTAssertEqual(days(s), before)
    }
}
