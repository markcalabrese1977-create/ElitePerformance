import XCTest
import SwiftData
import SwiftUI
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

// MARK: - Restore rest days

@MainActor
final class RestoreRestDaysTests: BlockRescheduleTestCase {

    /// Moves a session by hand, as earlier pushes left it.
    func put(_ s: Session, _ m: Int, _ day: Int) { s.date = at(m, day); s.plannedDate = s.date }

    func test_theRemainingSessions_getTheirRestDaysBack_fromTheNextOne() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2)
        for i in 0..<4 { s[i].status = .completed }
        put(s[4], 12, 19); put(s[5], 12, 20)                                            // Thu -> Sat, Fri -> Sun; Mon Dec 21 on as planned
        let extra = session(ctx, b, at(12, 23), week: 2, label: "Athletic", item()); put(s[8], 12, 25); put(s[9], 12, 26)
        try ctx.save()
        let p = BlockReschedule.planRestore(b, context: ctx, now: at(12, 18, 9))
        XCTAssertNil(p.refusal)
        XCTAssertEqual(new(p), ["12/19", "12/20", "12/24", "12/25", "12/26", "12/27"], "from Sat Dec 19; the added session keeps Wed Dec 23 and is stepped over")
        XCTAssertEqual(p.changes.count, 4); XCTAssertEqual(d(p.endAfter!), "12/27")
        XCTAssertEqual(p.longestRunAfter?.days, 5, "the added session makes it five")
        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 4)
        XCTAssertEqual(d(extra.date), "12/23"); XCTAssertEqual(days(Array(s[4...])), new(p)); XCTAssertEqual(s[9].plannedDate, s[9].date)
        XCTAssertTrue(BlockReschedule.planRestore(b, context: ctx, now: at(12, 18, 9)).changes.isEmpty, "done once, nothing is left to change")
    }

    func test_aMissedSession_goesFirst_fromToday_andOneMovedOnFromStays() throws {
        let ctx = try context(); let (b, s) = program(ctx); let now = at(12, 22, 9)       // Tue of week 2
        for i in [0, 1, 2, 3, 6] { s[i].status = .completed; done(s[i].items[0], reps: 8) }
        s[1].status = .planned; s[1].items[0].isCompleted = false; s[1].items[0].actualReps = []; s[1].items[0].actualLoads = []
        // Day 1 of week 1 was missed, and week 2's Day 1 was trained since: moved on from. Missed and still to do: Day 4 (Dec 17), Day 0 (Dec 18).
        try ctx.save()
        let p = BlockReschedule.planRestore(b, context: ctx, now: now)
        XCTAssertEqual(p.moves.map { "\($0.session.dayLabel!) \(d($0.oldDate))>\(d($0.newDate))" }.prefix(6),
                       ["Day 4 12/17>12/22", "Day 0 12/18>12/23", "Day 2 12/22>12/24", "Day 3 12/23>12/25", "Day 4 12/24>12/26", "Day 0 12/25>12/27"])
        XCTAssertEqual(new(p).suffix(4), ["12/30", "12/31", "1/1", "1/2"])
        XCTAssertFalse(p.moves.contains { $0.session === s[1] })
        // Trained today already: the missed one goes to tomorrow.
        s[7].status = .completed; try ctx.save()
        XCTAssertEqual(Array(new(BlockReschedule.planRestore(b, context: ctx, now: now)).prefix(2)), ["12/23", "12/24"])
    }

    func test_aSkippedOrDeletedDay_isLeftEmpty() throws {
        let ctx = try context(); let (b, s) = program(ctx); let now = at(12, 17, 9)
        for i in 0..<4 { s[i].status = .completed }
        s[6].skippedAt = now                                                            // Mon Dec 21
        ctx.delete(s[12]); try ctx.save()                                               // Tue Dec 29: a week of four
        let p = BlockReschedule.planRestore(b, context: ctx, now: now)
        XCTAssertEqual(new(p), ["12/17", "12/18", "12/22", "12/23", "12/24", "12/25", "12/28", "12/30", "12/31"])
        XCTAssertTrue(p.changes.isEmpty)
    }

    func test_sessionsOutOfProgramOrder_arePutBackInOrder() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2); let now = at(12, 11, 9)
        put(s[1], 12, 26); try ctx.save()                                               // week 1's Monday was moved past week 2's
        let p = BlockReschedule.planRestore(b, context: ctx, now: now)
        XCTAssertEqual(p.changes.map { d($0.newDate) }, ["12/14"])
        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 1); XCTAssertEqual(d(s[1].date), "12/14")
    }

    func test_whatItRefuses() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2); let now = at(12, 14, 9)
        s[0].status = .completed; for x in s[1...] { put(x, 12, cal.component(.day, from: x.date) + 1) }
        put(s[1], 12, 15); try ctx.save()                                                // everything a day late: the block ends Fri Dec 25
        put(s[5], 12, 18); try ctx.save()                                                // and Friday's rest is gone
        XCTAssertEqual(d(BlockReschedule.planRestore(b, context: ctx, now: now).endAfter!), "12/25")
        b.dayGaps = nil
        XCTAssertEqual(BlockReschedule.planRestore(b, context: ctx, now: now).refusal, .noPattern); XCTAssertNil(BlockReschedule.patternText(b))
        b.dayGaps = [1, 1, 5]
        XCTAssertEqual(BlockReschedule.planRestore(b, context: ctx, now: now).refusal, .noPattern, "five days a week don't fit three")
        b.dayGaps = [3, 1, 1, 1, 1]
        for x in s { x.status = .completed }
        XCTAssertEqual(BlockReschedule.planRestore(b, context: ctx, now: now).refusal, .nothingLeft)
    }

    func test_thePattern_inWords() throws {
        let ctx = try context()
        XCTAssertEqual(BlockReschedule.patternText(program(ctx).0), "Day 0, 2 rest days, then four days in a row")
        func t(_ g: [Int]) -> String { BlockReschedule.patternText(gaps: g, names: ["Push", "Pull", "Legs"]) }
        XCTAssertEqual(t([1, 1, 1, 1, 1, 2]), "Six days in a row, then 1 rest day")
        XCTAssertEqual(t([1, 2, 1, 3]), "Two days in a row, 1 rest day, two days in a row, then 2 rest days")
        XCTAssertEqual(t([2, 2, 3]), "Push, 1 rest day, Pull, 1 rest day, Legs, then 2 rest days")
        XCTAssertEqual(t([1, 1, 1, 1, 1, 1, 1]), "Seven days in a row, no rest days"); XCTAssertEqual(t([7]), "Push, then 6 rest days")
    }
}

@MainActor
final class RestoreRestDaysTextTests: BlockRescheduleTestCase {

    func test_theScreen_saysWhatMoves_whereItStarts_andWhatHappensToMissedSessions() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 2)
        XCTAssertTrue(RestoreRestDaysText.isOffered(for: b)); XCTAssertFalse(RestoreRestDaysText.isOffered(for: nil))
        for i in 0..<4 { s[i].status = .completed }
        s[5].date = at(12, 18); s[6].date = at(12, 19); try ctx.save()                  // Mon -> Sat: its rest days are gone
        var p = BlockReschedule.planRestore(b, context: ctx, now: at(12, 17, 9))
        XCTAssertEqual(RestoreRestDaysText.startLine(p), "Starts from your next session, Day 4 on Thu, Dec 17.")
        XCTAssertEqual(RestoreRestDaysText.summary(p), ["1 of 6 sessions moves", "The block still ends Thu, Dec 24", "Longest run of training days: 5 (now 6), Mon, Dec 14 to Fri, Dec 18"])
        XCTAssertEqual(p.moves.prefix(3).map(RestoreRestDaysText.line), ["Day 4  Thu, Dec 17 (stays)", "Day 0  Fri, Dec 18 (stays)", "Day 1  Sat, Dec 19 → Mon, Dec 21"])
        XCTAssertEqual(RestoreRestDaysText.confirmTitle(p), "Back up and move 1 session")
        p = BlockReschedule.planRestore(b, context: ctx, now: at(12, 19, 9))
        XCTAssertEqual(RestoreRestDaysText.startLine(p), "Starts today with the 2 sessions you missed, in program order. Skip a missed session first if you don't want to do it.")
        XCTAssertEqual(RestoreRestDaysText.summary(p)[1], "The block ends Sat, Dec 26 (now Thu, Dec 24)")
        XCTAssertEqual(RestoreRestDaysText.refusalText(.nextBlockStarts(day: at(12, 26), start: at(12, 25))), "A session would land on Sat, Dec 26, and your next block starts Fri, Dec 25. Move that start later, or let this block end there.")
        b.dayGaps = nil; XCTAssertTrue(RestoreRestDaysText.isOffered(for: b), "offered without a pattern: the schedule style is chosen there")
    }
}

/// The real screen, its real button and the real backup service, with a backup that can't be written.
@MainActor
final class RestoreRestDaysBackupFailureTests: BlockRescheduleTestCase {

    func test_whenTheBackupFails_nothingIsWritten_andTheLifterIsTold() async throws {
        // The screen reads the real clock, so the block starts tomorrow: two weeks of five days in a row, without their rest days.
        let ctx = try context(), b = block(ctx), today = cal.startOfDay(for: Date())
        b.dayGaps = [3, 1, 1, 1, 1]
        for n in 0..<10 {
            let day = cal.date(byAdding: .day, value: 1 + n % 5 + 7 * (n / 5), to: today)!
            session(ctx, b, day, week: n / 5 + 1, label: "Day \(n % 5)", item()).programIndex = n + 1
        }
        // A load the backup file can't hold: the real export fails, and no file is touched.
        b.sessions[0].items[0].suggestedLoad = .infinity
        try ctx.save()
        let plan = BlockReschedule.planRestore(b, context: ctx)
        XCTAssertTrue(plan.isApplicable, "there is something to move")
        let before = try stored()

        let backup = await AutoBackupService.shared.backUpBeforeMesoSeed(container: keep.last!)
        guard case .failure = backup else { return XCTFail("the backup was meant to fail") }

        var finished = false
        let window = try show(RestoreRestDaysFlow(meso: b, onFinish: { finished = true }).modelContext(ctx))
        defer { window.isHidden = true; window.rootViewController = nil }
        let title = RestoreRestDaysText.confirmTitle(plan)
        try await until("the confirm button") { self.element(title, in: window) != nil }
        XCTAssertTrue(element(title, in: window)!.accessibilityActivate(), "tapped")
        try await until("an answer") { finished || self.element("could not be backed up first", in: window) != nil }

        XCTAssertNotNil(element("Your data could not be backed up first", in: window), "the lifter is told")
        XCTAssertNotNil(element("Nothing has been changed.", in: window))
        XCTAssertNotNil(element("Back up now", in: window), "and can try again")
        XCTAssertFalse(finished, "the screen stays open")
        XCTAssertFalse(ctx.hasChanges)
        XCTAssertEqual(try stored(), before, "nothing was written")
    }

    /// Every session as saved, read by a context of its own.
    private func stored() throws -> [String] {
        try ModelContext(keep.last!).fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\.programIndex)]))
            .map { "\($0.programIndex ?? 0) \($0.dayLabel ?? "") \($0.date) \(String(describing: $0.plannedDate)) \($0.weekIndex) \($0.items.map(\.plannedLoadsBySet))" }
    }
}

// MARK: - The pattern editor

@MainActor
final class RestPatternEditorTests: BlockRescheduleTestCase {

    func day(_ name: String, _ sets: [MuscleGroup: Double]) -> RestPatternSuggestion.Day { .init(name: name, sets: sets) }

    func test_suggest_recommendsTheSwitch_onlyWhenTheDaysAlternateHalves() {
        let lower = day("Lower", [.quads: 10]), upper = day("Upper", [.chest: 10]), pull = day("Pull", [.back: 10]), full = day("Full", [.quads: 5, .chest: 5])
        func advice(_ d: RestPatternSuggestion.Day..., on: Bool = false) -> String? { RestPatternSuggestion.suggest(d, keepingHalvesApart: on).switchAdvice }
        XCTAssertEqual(advice(lower, upper, lower, upper, lower), RestPatternSuggestion.switchAdvice, "the last and first days are not neighbours here")
        XCTAssertTrue(RestPatternSuggestion.switchAdvice.contains(RestoreRestDaysText.switchTitle))
        XCTAssertNil(advice(upper, lower, pull, upper, lower, pull), "a pull next to a push")
        XCTAssertNil(advice(lower, upper, full), "a full-body day is neither")
        XCTAssertNil(advice(upper), "one day has nothing to alternate with")
        XCTAssertNil(advice(lower, upper, on: true), "it is on already")
    }

    func test_suggest_restsOnlyWhereTheSameHalf_andHalfTheWork_areShared() {
        let quads = day("Quads", [.quads: 10]), half = day("Half", [.quads: 5, .hamstrings: 5]), less = day("Less", [.quads: 4.9, .hamstrings: 5.1])
        let chest = day("Chest", [.chest: 10]), back = day("Back", [.back: 10])
        func gaps(_ d: RestPatternSuggestion.Day...) -> [Int] { RestPatternSuggestion.suggest(d).gaps }
        XCTAssertEqual(gaps(quads, half, chest), [2, 1, 1], "half is enough")
        XCTAssertEqual(gaps(quads, less, chest), [1, 1, 1], "49% isn't")
        XCTAssertEqual(gaps(half, chest, quads), [1, 1, 2], "the last day and the first are neighbours too")
        XCTAssertEqual(gaps(chest, back, quads), [1, 1, 1], "same half, different muscles")
        // A full-body day trains neither half most, so nothing is suggested around it, however much is shared.
        let full = day("Full", [.quads: 5, .chest: 5])
        let quadDay = day("Quads", [.quads: 4]), hamDay = day("Hams", [.hamstrings: 4])
        XCTAssertEqual(RestPatternSuggestion.suggest([quadDay, hamDay]).gaps, [1, 1])
        XCTAssertEqual(RestPatternSuggestion.suggest([quadDay, hamDay], keepingHalvesApart: true).gaps, [2, 2])
        XCTAssertEqual(RestPatternSuggestion.suggest([quadDay, hamDay], keepingHalvesApart: true).reasons.first,
                       "Quads, then Hams: both lower body, which this block keeps off back-to-back days, so 1 rest day between them.")
        XCTAssertEqual(RestPatternSuggestion.suggest([full, full], keepingHalvesApart: true).gaps, [1, 1], "full body never conflicts on region")
        let s = RestPatternSuggestion.suggest([full, full])
        XCTAssertEqual(s.gaps, [1, 1]); XCTAssertEqual(s.reasons.first, "Full trains both halves of the body, so no rest day is suggested around it.")
        XCTAssertEqual(RestPatternSuggestion.suggest([day("Core", [:]), quads]).reasons, ["Core has no exercises with a known muscle, so no rest day is suggested around it."])
    }

    func test_suggest_countsCoreForNeitherHalf() {
        var a = RestPatternSuggestion.Day(name: "A")
        a.credit([.abs: 1, .lowerBack: 0.5], sets: 20); XCTAssertNil(a.region)
        a.credit([.adductors: 1], sets: 3); XCTAssertEqual(a.region, .lower)
    }

    /// Two lower days with an upper one between: Legs 1, Push, Legs 2.
    func legs(_ ctx: ModelContext, from first: Date? = nil) -> (MesoBlock, [Session]) {
        let b = block(ctx); b.dayGaps = [2, 2, 3]
        var all: [Session] = []
        for n in 0..<6 {
            let s = session(ctx, b, cal.date(byAdding: .day, value: [0, 2, 4][n % 3] + 7 * (n / 3), to: first ?? at(12, 14))!, week: n / 3 + 1,
                            label: ["Legs 1", "Push", "Legs 2"][n % 3], item(id: ["leg_extension", "bench_press", "leg_extension"][n % 3]))
            s.programIndex = n + 1; all.append(s)
        }
        return (b, all)
    }

    func test_suggest_ignoresSessionsTheLifterAdded_andUsesACustomExercisesGroup() throws {
        let ctx = try context(); let (b, s) = legs(ctx)
        // An added chest day under the name of a program day would tip it to the upper body if it counted.
        let extra = session(ctx, b, at(12, 15), week: 1, label: "Legs 2", item(id: "bench_press")); extra.items[0].targetSets = 40
        XCTAssertEqual(RestPatternSuggestion.suggest(for: b, context: ctx)?.gaps, [1, 1, 2])
        let custom = CustomExercise(id: "custom_x", name: "My lift", primaryMuscleRaw: MuscleGroup.chest.rawValue, isCompound: nil); ctx.insert(custom)
        for x in s where x.dayLabel == "Legs 2" { x.items[0].exerciseId = "custom_x" }
        XCTAssertEqual(RestPatternSuggestion.suggest(for: b, context: ctx)?.gaps, [1, 2, 1], "an unmapped custom counts for its group")
        b.dayGaps = nil; XCTAssertNil(RestPatternSuggestion.suggest(for: b, context: ctx))
    }

    func test_anEditedPattern_isPreviewed_thenStoredWithTheDates_orNotAtAll() throws {
        let ctx = try context(); let (b, s) = legs(ctx); try ctx.save()
        let p = BlockReschedule.planRestore(b, gaps: [1, 1, 2], context: ctx, now: at(12, 14, 9)), before = days(s)
        XCTAssertEqual(new(p), ["12/14", "12/15", "12/16", "12/18", "12/19", "12/20"]); XCTAssertEqual(p.pattern, [1, 1, 2])
        XCTAssertEqual(b.dayGaps, [2, 2, 3]); XCTAssertFalse(ctx.hasChanges, "a preview writes nothing")
        for hooks in [SessionItemEditService.ApplyHooks(forceVerificationFailure: true), .init(forceSaveFailure: true)] {
            XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx, hooks: hooks))
            XCTAssertEqual(b.dayGaps, [2, 2, 3], "put back with the dates"); XCTAssertEqual(days(s), before); XCTAssertFalse(ctx.hasChanges)
        }
        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 5)
        let stored = try XCTUnwrap(ModelContext(keep.last!).fetch(FetchDescriptor<MesoBlock>()).first)
        XCTAssertEqual(stored.dayGaps, [1, 1, 2]); XCTAssertEqual(days(s), new(p))
        XCTAssertFalse(BlockReschedule.planRestore(b, gaps: [1, 1, 2], context: ctx, now: at(12, 14, 9)).isApplicable, "done once, nothing is left")
        for bad in [[1, 1], [0, 1, 2]] { XCTAssertEqual(BlockReschedule.planRestore(b, gaps: bad, context: ctx, now: at(12, 14, 9)).refusal, .noPattern) }
    }

    func test_aPatternThatMovesNoSession_isStillSaved() throws {
        let ctx = try context(); let (b, s) = legs(ctx)
        for x in s.prefix(5) { x.status = .completed }; try ctx.save()                  // one session left: no gap to change
        let p = BlockReschedule.planRestore(b, gaps: [1, 1, 2], context: ctx, now: at(12, 23, 9))
        XCTAssertTrue(p.isApplicable); XCTAssertEqual(RestoreRestDaysText.confirmTitle(p), "Back up and save the pattern")
        XCTAssertEqual(RestoreRestDaysText.summary(p).first, "No session moves"); XCTAssertEqual(RestoreRestDaysText.summary(p).last, "The new rest pattern is saved to this block")
        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 0); XCTAssertEqual(b.dayGaps, [1, 1, 2])
    }

    func test_theWords() {
        XCTAssertEqual((0...2).map(RestoreRestDaysText.rest), ["No rest day after", "1 rest day after", "2 rest days after"])
        XCTAssertNil(RestoreRestDaysText.weekdayNote([3, 1, 1, 1, 1]))
        XCTAssertEqual(RestoreRestDaysText.weekdayNote([1, 1, 1, 1, 2]), "This pattern repeats every 6 days, not 7, so your training days will stop falling on the same weekdays.")
    }

    /// The real screen: Suggest fills in the pattern, says why and updates the preview, and writes nothing.
    func test_theScreen_suggestUpdatesThePreview_andWritesNothing() async throws {
        let ctx = try context(), (b, s) = legs(ctx, from: cal.startOfDay(for: Date())); try ctx.save()
        let before = days(s)
        let window = try show(RestoreRestDaysFlow(meso: b, onFinish: {}).modelContext(ctx))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("the editor") { self.element("Suggest", in: window) != nil }
        XCTAssertNotNil(element("Legs 1, 1 rest day, Push, 1 rest day, Legs 2, then 2 rest days", in: window))
        XCTAssertNil(element("Back up and", in: window), "nothing to confirm yet")
        XCTAssertTrue(element("Suggest", in: window)!.accessibilityActivate(), "tapped")
        try await until("the confirm button") { self.element("Back up and move 5 sessions", in: window) != nil }
        XCTAssertNotNil(element("Three days in a row, then 1 rest day", in: window))
        XCTAssertNotNil(element("This pattern repeats every 4 days, not 7", in: window))
        XCTAssertEqual(b.dayGaps, [2, 2, 3]); XCTAssertEqual(days(s), before); XCTAssertFalse(ctx.hasChanges)
    }
}

// MARK: - Start next meso with the pattern

@MainActor
final class NextMesoPatternTests: BlockRescheduleTestCase {
    typealias Service = SessionItemEditService

    /// Three finished weeks of a five-day block whose days have wandered over the weekdays.
    func finished(_ ctx: ModelContext, gaps: [Int]?) throws -> (MesoBlock, [Session]) {
        let (b, s) = program(ctx, weeks: 3); b.dayGaps = gaps
        for (n, x) in s.enumerated() { x.date = at(11, 16 + n); x.status = .completed; done(x.items[0], reps: 8) }      // Nov 16 to 30, a session a day
        try ctx.save()
        return (b, s)
    }
    func plan(_ b: MesoBlock, _ ctx: ModelContext, start: Date?) -> Service.NextMesoPlan {
        Service.planNextMeso(meso: b, name: "Next", startDate: start, endOldMesoNow: false, context: ctx, now: at(12, 1, 9))
    }

    func test_theNewBlock_isLaidOutWithThePattern_fromTheChosenDate_andKeepsIt() throws {
        let ctx = try context(); let (b, _) = try finished(ctx, gaps: [1, 1, 1, 1, 2])
        let p = plan(b, ctx, start: at(12, 3))
        XCTAssertEqual(p.refusals, []); XCTAssertEqual(p.collisions.count, 0)
        XCTAssertEqual(p.sessions.map { d($0.date) }, ["12/3", "12/4", "12/5", "12/6", "12/7", "12/9", "12/10", "12/11", "12/12", "12/13", "12/15", "12/16", "12/17", "12/18", "12/19"])
        XCTAssertEqual(p.sessions.map { $0.dayLabel! }, (0..<15).map { "Day \($0 % 5)" }); XCTAssertEqual(p.sessions.map(\.weekIndex), (0..<15).map { $0 / 5 + 1 })
        XCTAssertEqual(StartNextMesoModel.layoutText(p), "The first session is on this date, and the block keeps this one's rest pattern. Five days in a row, then 1 rest day.")
        let new = try Service.startNextMeso(p, in: ctx).meso
        XCTAssertEqual(new.dayGaps, [1, 1, 1, 1, 2]); XCTAssertEqual(b.dayGaps, [1, 1, 1, 1, 2])
        XCTAssertEqual(new.sessions.sorted { $0.date < $1.date }.map { d($0.date) }, p.sessions.map { d($0.date) })
        XCTAssertFalse(BlockReschedule.planRestore(new, context: ctx, now: at(12, 1, 9)).isApplicable, "Restore rest days finds nothing to move")
    }

    func test_withoutAStoredPattern_eachDayKeepsItsUsualWeekday() throws {
        let ctx = try context(); let (b, s) = program(ctx, weeks: 3)
        for x in s { x.date = cal.date(byAdding: .day, value: -28, to: x.date)!; x.status = .completed }                 // Fri, Mon-Thu, to Thu Dec 3
        b.dayGaps = nil; try ctx.save()
        let now = at(12, 4, 9), p = Service.planNextMeso(meso: b, name: "Next", startDate: at(12, 6), endOldMesoNow: false, context: ctx, now: now)
        XCTAssertEqual(p.refusals, []); XCTAssertNil(p.pattern)
        XCTAssertEqual(p.sessions.prefix(6).map { d($0.date) }, ["12/11", "12/14", "12/15", "12/16", "12/17", "12/18"], "from the first Friday")
        XCTAssertEqual(StartNextMesoModel.layoutText(p), "Each day type keeps its usual weekday, and weeks start on your first day.")
        XCTAssertEqual(try XCTUnwrap(Service.defaultNextMesoStart(for: b)), at(12, 4), "the day after the last session")
        // A pattern the sessions don't fit is no pattern.
        b.dayGaps = [1, 1, 5]; XCTAssertNil(Service.planNextMeso(meso: b, name: "Next", startDate: at(12, 6), endOldMesoNow: false, context: ctx, now: now).pattern)
    }

    func test_theDefaultStart_leavesTheRestAfterTheLastDay() throws {
        let ctx = try context(); let (b, s) = try finished(ctx, gaps: [1, 1, 1, 1, 3])
        XCTAssertEqual(Service.defaultNextMesoStart(for: b).map(d), "12/3", "Day 4 on Nov 30, two rest days")
        session(ctx, b, at(12, 5), week: 3, label: "Athletic", item(), status: .completed)
        XCTAssertEqual(Service.defaultNextMesoStart(for: b).map(d), "12/6", "never on or before a day that's taken")
        b.dayGaps = nil; ctx.delete(s[14]); XCTAssertEqual(Service.defaultNextMesoStart(for: b).map(d), "12/6")
    }

    func test_aDayTheOldBlockWasMissing_leavesItsPlaceEmpty() throws {
        let ctx = try context(); let (b, s) = try finished(ctx, gaps: [1, 1, 1, 1, 2])
        ctx.delete(s[7]); try ctx.save()                                                                              // Day 2 of week 2
        XCTAssertEqual(plan(b, ctx, start: at(12, 3)).sessions.map { d($0.date) }, ["12/3", "12/4", "12/5", "12/6", "12/7", "12/9", "12/10", "12/12", "12/13", "12/15", "12/16", "12/17", "12/18", "12/19"])
    }
}

/// Showing a real screen and finding what it says.
extension BlockRescheduleTestCase {

    func show(_ view: some View) throws -> UIWindow {
        // SwiftUI builds its accessibility elements only while something is reading them, as UI tests do.
        let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
        let set = try XCTUnwrap(dlsym(lib, "_AXSSetAutomationEnabled")), get = try XCTUnwrap(dlsym(lib, "_AXSAutomationEnabled"))
        let was = unsafeBitCast(get, to: (@convention(c) () -> Int32).self)()
        let enable = unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)
        enable(1); addTeardownBlock { enable(was) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.windowLevel = .alert
        // Tall, so a Form builds the rows a phone would scroll to.
        window.frame = CGRect(x: 0, y: 0, width: window.frame.width, height: 2000)
        window.isHidden = false
        return window
    }

    /// The first element whose label contains `text`, in the window or a sheet over it.
    func element(_ text: String, in window: UIWindow) -> NSObject? {
        var roots: [NSObject] = [], top = window.rootViewController
        while let vc = top { roots.append(vc.view); top = vc.presentedViewController }
        var seen = Set<ObjectIdentifier>()
        func find(_ o: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(o)).inserted else { return nil }
            if o.isAccessibilityElement, o.accessibilityLabel?.contains(text) == true { return o }
            let children = (o.accessibilityElements as? [NSObject] ?? []) + ((o as? UIView)?.subviews ?? [])
            for c in children { if let hit = find(c) { return hit } }
            return nil
        }
        for r in roots.reversed() { if let hit = find(r) { return hit } }
        return nil
    }

    func until(_ what: String, _ done: @escaping () -> Bool) async throws {
        for _ in 0..<250 { if done() { return }; try await Task.sleep(nanoseconds: 40_000_000) }
        XCTFail("waited 10 s for \(what)")
        throw CancellationError()
    }
}

/// The real Dec 25 backups (skipped when they aren't in Downloads).
@MainActor
final class RestoreRestDaysRealBackupTests: BlockRescheduleTestCase {
    let angela = "ElitePerformance_Backup_v1_2026-12-25_15-40-28.json", mark = "ElitePerformance_Backup_v1_2026-12-25_15-00-54.json"
    var now: Date { at(12, 25, 16) }

    /// The backup after a launch, which fills in the pattern.
    func launched(_ file: String) throws -> (ModelContext, MesoBlock) {
        let path = NSHomeDirectory().components(separatedBy: "/Library").first! + "/Downloads/" + file
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "no \(file) in Downloads")
        let saved = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasSuffix(".completed") }
        addTeardownBlock { @MainActor in for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) } }
        pin(now); _ = try context()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: keep.last!)
        MesoLifecycle.clearScheduledNextMeso()
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
        StartupBackfills.run(using: keep.last!)
        let ctx = ModelContext(keep.last!)
        return (ctx, try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }))
    }

    /// "sessions[id].date" and so on: every exported value by path, sessions by id.
    func flat() throws -> [String: String] {
        let r = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ModelContext(keep.last!))
        defer { try? FileManager.default.removeItem(at: r.url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: r.url)) as? [String: Any]), out: [String: String] = [:]
        for k in ["exportedAt", "metadata"] { root.removeValue(forKey: k) }
        root["sessions"] = Dictionary(uniqueKeysWithValues: (root["sessions"] as! [[String: Any]]).map { ($0["id"] as! String, $0) })
        func walk(_ v: Any, _ p: String) {
            if let o = v as? [String: Any] { for (k, x) in o { walk(x, p + "/" + k) } }
            else if let a = v as? [Any] { for (i, x) in a.enumerated() { walk(x, p + "/\(i)") } }
            else { out[p] = "\(v)" }
        }
        walk(root, "")
        return out
    }

    func test_angelasBlock_getsItsRestDaysBack_onlyDatesChange_andALaunchChangesNothing() throws {
        let (ctx, block) = try launched(angela)
        XCTAssertEqual(BlockReschedule.patternText(block), "Lower A, 2 rest days, then four days in a row")
        let before = try flat()
        let p = BlockReschedule.planRestore(block, context: ctx, now: now)
        XCTAssertNil(p.refusal)
        XCTAssertEqual(p.moves.prefix(8).map { "\($0.session.dayLabel!) \(d($0.newDate))" },
                       ["Lower C 12/26", "Lower A 12/27", "Upper A 12/30", "Lower B 12/31", "Upper B 1/1", "Lower C 1/2", "Lower A 1/3", "Upper A 1/6"])
        XCTAssertEqual(p.moves.count, 26); XCTAssertEqual(p.changes.count, 24); XCTAssertEqual(p.moves.last.map { "\($0.session.dayLabel!) \(d($0.newDate))" }, "Lower C 1/30")
        XCTAssertEqual([p.endBefore, p.endAfter].map { d($0!) }, ["1/28", "1/30"])
        XCTAssertEqual(p.longestRunBefore?.days, 8); XCTAssertEqual(p.longestRunAfter?.days, 5)
        XCTAssertEqual(try flat(), before, "the preview writes nothing")

        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), 24)
        let after = try flat(), changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        let moved = Set(p.changes.map { $0.session.id!.uuidString })
        XCTAssertEqual(changed, Set(moved.flatMap { ["/sessions/\($0)/date", "/sessions/\($0)/plannedDate"] }))
        StartupBackfills.run(using: keep.last!)
        XCTAssertEqual(try flat(), after, "a launch afterwards changes nothing")
    }

    func test_marksBlock_isAlreadyOnItsPattern() throws {
        let (ctx, block) = try launched(mark)
        let p = BlockReschedule.planRestore(block, context: ctx, now: now)
        XCTAssertNil(p.refusal); XCTAssertEqual(p.moves.count, 71); XCTAssertEqual(p.changes.count, 0); XCTAssertFalse(p.isApplicable)
        XCTAssertEqual(p.endBefore, p.endAfter); XCTAssertEqual(p.longestRunBefore, p.longestRunAfter)
        XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx)) { XCTAssertEqual($0 as? BlockReschedule.RescheduleError, .nothingToChange) }
    }

    func test_angela_suggest_restsOnlyAfterLowerC_andTheScheduleKeepsLowerAndUpperDaysApart() throws {
        let (ctx, block) = try launched(angela), before = try flat()
        let s = try XCTUnwrap(RestPatternSuggestion.suggest(for: block, context: ctx))
        XCTAssertEqual(BlockReschedule.dayNames(block), ["Lower A", "Upper A", "Lower B", "Upper B", "Lower C"])
        XCTAssertEqual(s.gaps, [1, 1, 1, 1, 2])
        XCTAssertEqual(s.reasons, ["Lower C, then Lower A: both lower body, and about 88% of their muscle work is the same, so 1 rest day between them.",
                                   "The other neighbouring days train different halves of the body, so no rest day."])
        let p = BlockReschedule.planRestore(block, gaps: s.gaps, context: ctx, now: now)
        XCTAssertNil(p.refusal); XCTAssertEqual(p.moves.count, 26)
        XCTAssertEqual(p.moves.prefix(7).map { "\($0.session.dayLabel!) \(d($0.newDate))" },
                       ["Lower C 12/26", "Lower A 12/28", "Upper A 12/29", "Lower B 12/30", "Upper B 12/31", "Lower C 1/1", "Lower A 1/3"])
        XCTAssertEqual(try flat(), before, "suggesting and previewing write nothing"); XCTAssertFalse(ctx.hasChanges)

        XCTAssertEqual(try BlockReschedule.apply(p, in: ctx), p.changes.count)
        assertNoTwoOfAKind(block)
        let after = try flat(), changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        let pattern = changed.filter { $0.contains("/dayGaps/") }, dates = Set(p.changes.flatMap { ["/sessions/\($0.session.id!.uuidString)/date", "/sessions/\($0.session.id!.uuidString)/plannedDate"] })
        XCTAssertEqual(changed.subtracting(pattern), dates, "only dates")
        XCTAssertEqual(pattern.sorted().map { "\(before[$0]!)>\(after[$0]!)" }, ["3>1", "1>2"], "and the pattern")
        StartupBackfills.run(using: keep.last!)
        XCTAssertEqual(try flat(), after, "a launch keeps the edited pattern")
    }

    /// Lower and upper alternate over the whole block, sessions already done included.
    func assertNoTwoOfAKind(_ block: MesoBlock, file: StaticString = #filePath, line: UInt = #line) {
        let all = block.sessions.filter { $0.programIndex != nil }.sorted { $0.date < $1.date }
        for (a, b) in zip(all, all.dropFirst()) where a.dayLabel!.prefix(5) == b.dayLabel!.prefix(5) {
            XCTAssertGreaterThan(cal.dateComponents([.day], from: cal.startOfDay(for: a.date), to: cal.startOfDay(for: b.date)).day!, 1,
                                 "\(a.dayLabel!) \(d(a.date)), \(b.dayLabel!) \(d(b.date))", file: file, line: line)
        }
    }

    func test_angela_startNextMeso_afterThePatternChange_keepsTheSpacing() throws {
        let (ctx, block) = try launched(angela)
        try BlockReschedule.apply(BlockReschedule.planRestore(block, gaps: [1, 1, 1, 1, 2], context: ctx, now: now), in: ctx)
        XCTAssertEqual(block.sessions.map(\.date).max().map(d), "1/25"); XCTAssertEqual(StartNextMesoModel.defaultStart(for: block, now: now), cal.date(from: DateComponents(year: 2027, month: 1, day: 27)))
        for start in [at(12, 26), StartNextMesoModel.defaultStart(for: block, now: now)] {
            let p = SessionItemEditService.planNextMeso(meso: block, name: "Next", startDate: start, endOldMesoNow: true, context: ctx, now: now)
            XCTAssertEqual(p.refusals, []); XCTAssertEqual(p.collisions.count, 0); XCTAssertEqual(p.sessions.count, 50)
            XCTAssertEqual(p.sessions.first?.date, start)
            XCTAssertEqual(p.sessions.map { $0.dayLabel! }, (0..<50).map { ["Lower A", "Upper A", "Lower B", "Upper B", "Lower C"][$0 % 5] })
            XCTAssertEqual(zip(p.sessions, p.sessions.dropFirst()).map { cal.dateComponents([.day], from: $0.date, to: $1.date).day! }, (0..<49).map { $0 % 5 == 4 ? 2 : 1 })
        }
        let p = SessionItemEditService.planNextMeso(meso: block, name: "Next", startDate: StartNextMesoModel.defaultStart(for: block, now: now), endOldMesoNow: true, context: ctx, now: now)
        let new = try SessionItemEditService.startNextMeso(p, in: ctx).meso
        XCTAssertEqual(new.sessions.count, 50); XCTAssertEqual(new.dayGaps, [1, 1, 1, 1, 2]); assertNoTwoOfAKind(new)
    }

    /// His pattern is a whole week, so from his default start each day stays on its weekday, as without a stored pattern.
    func test_mark_startNextMeso_hasTheSameDatesAsWithoutAPattern() throws {
        let (ctx, block) = try launched(mark)
        let start = StartNextMesoModel.defaultStart(for: block, now: now)
        XCTAssertEqual(cal.component(.weekday, from: start), 6, "his Thursday of rest, then Friday")
        func dates() -> [Date] { SessionItemEditService.planNextMeso(meso: block, name: "Next", startDate: start, endOldMesoNow: true, context: ctx, now: now).sessions.map(\.date) }
        let with = dates(); block.dayGaps = nil
        XCTAssertEqual(with.count, 72); XCTAssertEqual(with, dates())
    }

    func test_mark_suggest_hasNoRestDays_andHisOwnPatternMovesNothing() throws {
        let (ctx, block) = try launched(mark)
        XCTAssertEqual(block.dayGaps, [1, 1, 1, 1, 1, 2])
        let s = try XCTUnwrap(RestPatternSuggestion.suggest(for: block, context: ctx))
        XCTAssertEqual(s.gaps, [1, 1, 1, 1, 1, 1])
        XCTAssertEqual(s.reasons, ["Pull A, then Push B: both upper body, but only about 30% of their muscle work is the same, so no rest day.",
                                   "Pull B, then Push A: both upper body, but only about 27% of their muscle work is the same, so no rest day.",
                                   "The other neighbouring days train different halves of the body, so no rest day."])
        let p = BlockReschedule.planRestore(block, gaps: block.dayGaps, context: ctx, now: now)
        XCTAssertNil(p.refusal); XCTAssertEqual(p.moves.count, 71); XCTAssertEqual(p.changes.count, 0); XCTAssertNil(p.pattern); XCTAssertFalse(p.isApplicable)
    }

    func test_aScheduledBlock_refusesIt() throws {
        let (ctx, block) = try launched(angela)
        let draft = MesoBlock(name: "Next", startDate: cal.date(from: DateComponents(year: 2027, month: 1, day: 29))!, status: .draft); ctx.insert(draft)
        session(ctx, draft, draft.startDate, item()).programIndex = 1; try ctx.save()
        let before = try flat(), p = BlockReschedule.planRestore(block, context: ctx, now: now)
        guard case .nextBlockStarts(let day, let start)? = p.refusal else { return XCTFail("\(String(describing: p.refusal))") }
        XCTAssertEqual(d(day), "1/29"); XCTAssertEqual(start, draft.startDate)
        XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx)); XCTAssertEqual(try flat(), before)
    }
}
