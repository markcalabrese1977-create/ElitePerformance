import XCTest
import SwiftData
import SwiftUI
import Combine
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

    /// Fixed load: an older session saved again does not put its load over a later one's, even onto a session nobody has trained yet.
    func test_fixedLoad_anOlderSessionSavedAgain_leavesTheLaterLoad() throws {
        let b = try make(.flexible)
        let profile = UserProfile()
        profile.setProgressionExempt(true, exerciseId: b.done.items[0].exerciseId)
        b.ctx.insert(profile)
        b.first.items[0].suggestedLoad = 100; b.first.items[0].plannedLoadsBySet = [100, 100, 100]
        try finish(b.second, on: 15, in: b.ctx)                   // done ahead of Dec 14's session, at 100
        PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.done, now: now)
        XCTAssertEqual(b.first.items[0].suggestedLoad, 100, accuracy: 0.001, "not the older 110")
    }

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
final class FlexibleSourceTests: FlexibleOrderTestCase {

    private func written(_ b: Block, week: Int) -> Double? {
        PlaceholderRefresh.plan(in: b.ctx, now: now).first { !$0.noteOnly && $0.session.weekIndex == week }?.newLoad
    }

    private func performed(_ s: Session, on day: Int, load: Double, _ ctx: ModelContext) throws {
        done(s.items[0], reps: 8, load: load)
        s.status = .completed; s.date = at(12, day, 12); s.completedAt = s.date
        try ctx.save()
    }

    /// Finished with nothing performed, so the next session goes to the source lookups.
    private func emptyFinish(_ s: Session, _ ctx: ModelContext) throws {
        s.status = .completed; s.completedAt = s.date
        try ctx.save()
    }

    func test_anOverdueSessionsWork_isASourceThoughDatedAfterTheTarget() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            try performed(b.first, on: 30, load: 120, b.ctx)       // week 2, done after week 4's date
            try emptyFinish(b.second, b.ctx)
            if style == .flexible { XCTAssertEqual(written(b, week: 4), 120) }
            else { XCTAssertNotEqual(written(b, week: 4), 120, "Fixed days reads only what is dated before the target") }
        }
    }

    func test_aLaterProgramSessionDoneEarly_isNotASource() throws {
        let b = try make(.flexible)
        try performed(b.next, on: 13, load: 130, b.ctx)            // week 4, done before weeks 2 and 3
        try emptyFinish(b.first, b.ctx)
        XCTAssertEqual(written(b, week: 3), 110, "week 1's, the one before it in the program")
    }
}

@MainActor
final class FlexibleSameEveryWeekTests: FlexibleOrderTestCase {

    /// Week 2 moved to Dec 30, after weeks 3 and 4.
    private func moved(_ style: ScheduleStyle) throws -> Block {
        let b = try make(style, wave: "a")
        b.first.date = at(12, 30, 12)
        try b.ctx.save()
        return b
    }

    func test_theRemainingSessions_areListedInProgramOrder() throws {
        for (style, weeks) in [(ScheduleStyle.fixed, [3, 4, 2]), (.flexible, [2, 3, 4])] {
            let b = try moved(style)
            let plan = SessionItemEditService.planSameEveryWeek(meso: b.meso, keep: "a", context: b.ctx, now: now)
            XCTAssertNil(plan.refusal, "\(style)")
            XCTAssertEqual(plan.sessionsListed.map(\.weekIndex), weeks, "\(style)")
            XCTAssertEqual(plan.changes.map { $0.session.weekIndex }, weeks, "\(style)")
        }
    }

    func test_theReplayedLoad_startsAtTheNextSessionInProgramOrder() throws {
        let b = try moved(.flexible)
        let plan = SessionItemEditService.planSameEveryWeek(meso: b.meso, keep: "a", context: b.ctx, now: now)
        let after = Dictionary(uniqueKeysWithValues: plan.changes.map { ($0.session.weekIndex, $0.after.suggestedLoad) })
        XCTAssertGreaterThan(after[2] ?? 0, 100)
        XCTAssertEqual(after[3], after[2], "week 3 takes week 2's")
        XCTAssertEqual(after[4], after[2])
    }
}

@MainActor
final class FlexibleReplaceTests: FlexibleOrderTestCase {

    /// Week 3 moved to Dec 30, past week 4's date: carry-forward goes 2, 3, 4 and the dates say 2, 4, 3.
    func test_replaceAccepts_aCarryChainInProgramOrder() throws {
        let b = try make(.flexible)
        b.second.date = at(12, 30, 12)
        try b.ctx.save()
        let plan = SessionItemEditService.planReplace(meso: b.meso, dayLabel: b.first.dayLabel, from: b.first.items[0].exerciseId,
                                                      to: "incline_db_press", scope: .allRemaining, context: b.ctx, now: now)
        XCTAssertEqual(plan.targets.count, 3)
        XCTAssertNoThrow(try SessionItemEditService.apply(plan, in: b.ctx))
        XCTAssertEqual([b.first, b.second, b.next].map { $0.items[0].exerciseId }, Array(repeating: "incline_db_press", count: 3))
    }
}

/// Both styles: carry-forward writes nothing onto a skipped session, also one dated after the finished session.
@MainActor
final class SkippedTargetTests: FlexibleOrderTestCase {

    /// Week 2 done on Dec 15; week 3 (Dec 21, still to come) skipped.
    private func skippedAhead(_ style: ScheduleStyle, wave: String? = nil) throws -> Block {
        let b = try make(style, wave: wave)
        b.second.skippedAt = now
        empty(b.second, b.next)
        try finish(b.first, on: 15, in: b.ctx)
        return b
    }

    func test_carryForward_passesOverASkippedSessionDatedAfterTheFinish() throws {
        for style in ScheduleStyle.allCases {
            let b = try skippedAhead(style)
            PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.first, now: at(12, 15, 13))
            XCTAssertEqual(b.second.items[0].suggestedLoad, 0, "\(style)")
            XCTAssertGreaterThan(b.next.items[0].suggestedLoad, 0, "\(style)")
        }
    }

    func test_replaceAccepts_aChainWithASkippedSessionInIt() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.second.skippedAt = now
            try b.ctx.save()
            let plan = SessionItemEditService.planReplace(meso: b.meso, dayLabel: b.first.dayLabel, from: b.first.items[0].exerciseId,
                                                          to: "incline_db_press", scope: .allRemaining, context: b.ctx, now: at(12, 8, 9))
            XCTAssertEqual(plan.targets.count, 3, "\(style): the skipped session is still replaced")
            XCTAssertNoThrow(try SessionItemEditService.apply(plan, in: b.ctx), "\(style)")
        }
    }

    func test_sameEveryWeek_readsTheDecisionOffTheFirstSessionNotSkipped() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style, wave: "a")
            b.first.skippedAt = now                                // week 2, the first of what is left
            try b.ctx.save()
            let plan = SessionItemEditService.planSameEveryWeek(meso: b.meso, keep: "a", context: b.ctx, now: now)
            let after = Dictionary(uniqueKeysWithValues: plan.changes.map { ($0.session.weekIndex, $0.after.suggestedLoad) })
            XCTAssertGreaterThan(after[3] ?? 0, 100, "\(style)")
            XCTAssertEqual(after[4], after[3], "\(style)")
        }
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

    /// Week 3 moved to Dec 30, past week 4's date: the date order no longer is the program order.
    func test_insertingAndRemovingADeload_keepProgramOrder() throws {
        for (style, inserted) in [(ScheduleStyle.fixed, [3, 5, 4]), (.flexible, [3, 4, 5])] {
            let b = try make(style)
            b.second.date = at(12, 30, 12)
            try b.ctx.save()
            try SessionItemEditService.insertDeloadWeek(
                SessionItemEditService.planInsertDeloadWeek(meso: b.meso, context: b.ctx, now: now, week: 3), in: b.ctx)
            let deload = try XCTUnwrap(b.meso.sessions.first { $0.insertedDeload == true })
            XCTAssertEqual([deload, b.second, b.next].map(\.programIndex), inserted.map { $0 }, "\(style)")

            try SessionItemEditService.removeInsertedDeloadWeek(
                SessionItemEditService.planRemoveInsertedDeloadWeek(meso: b.meso, context: b.ctx, now: now), in: b.ctx)
            XCTAssertEqual([b.second, b.next].map(\.programIndex), style == .flexible ? [3, 4] : [4, 3], "\(style)")
        }
    }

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

/// Angela's Dec 25 20:33 backup, her block set one way or the other, sessions finished through the session screen's own path.
/// TEST_RUNNER_EP_ANGELA_1225.
@MainActor
final class FlexibleOrderAngelaBackupTests: XCTestCase {

    private var keep: [ModelContainer] = []

    private struct Store { let container: ModelContainer, ctx: ModelContext, all: [Session] }

    private func day(_ month: Int, _ day: Int, year: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 18))!
    }

    private func pin(_ now: Date) { SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now } }

    private func restore(_ style: ScheduleStyle, launchedAt now: Date, backup: String = "EP_ANGELA_1225") throws -> Store {
        guard let path = ProcessInfo.processInfo.environment[backup] else { throw XCTSkip("set TEST_RUNNER_\(backup)") }
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
        pin(now)
        let c = try BackupTestSupport.makeContainer()
        keep.append(c)
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        try ctx.fetch(FetchDescriptor<MesoBlock>()).filter { $0.status == .active }.forEach { $0.scheduleStyle = style.rawValue }
        try ctx.save()
        StartupBackfills.run(using: c)
        let fresh = ModelContext(c)
        return Store(container: c, ctx: fresh, all: try fresh.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)])))
    }

    private func session(_ index: Int, _ store: Store) throws -> Session { try XCTUnwrap(store.all.first { $0.programIndex == index && $0.meso?.status == .active }) }

    /// Every planned load of the block's other sessions, by program index and exercise.
    private func loads(_ store: Store, besides done: Int) -> [String: [Double]] {
        var out: [String: [Double]] = [:]
        for s in store.all where s.programIndex != nil && s.programIndex != done {
            for i in s.items { out["\(s.programIndex!)|\(i.exerciseId)"] = [i.suggestedLoad] + i.plannedLoadsBySet }
        }
        return out
    }

    /// Logs every planned set 10 lb over its planned load (so a carried load is visible) and finishes. Returns what changed elsewhere.
    private func finish(_ index: Int, at now: Date, _ store: Store) throws -> [String: (before: [Double], after: [Double])] {
        pin(now)
        let before = loads(store, besides: index)
        let vm = SessionScreenViewModel(session: try session(index, store))
        for ex in vm.exercises {
            for set in ex.sets where ex.isPlannedRow(set) {
                let load = Double(set.plannedLoadText).map { $0 > 0 ? LoadFormatter.number($0 + 10) : set.plannedLoadText } ?? set.plannedLoadText
                vm.updateActualLoad(exerciseID: ex.id, setIndex: set.index, text: load)
                vm.updateActualReps(exerciseID: ex.id, setIndex: set.index, text: "\(set.plannedReps)")
                vm.handleSetLogged(exerciseID: ex.id, setIndex: set.index, context: store.ctx)
            }
        }
        XCTAssertTrue(vm.isSessionComplete, "session \(index)")
        try vm.finish(using: store.ctx, recap: vm.buildRecap(using: store.ctx))
        XCTAssertEqual(try session(index, store).status, .completed, "session \(index)")
        let after = loads(store, besides: index)
        return Dictionary(uniqueKeysWithValues: before.keys.filter { before[$0] != after[$0] }.map { ($0, (before[$0]!, after[$0]!)) })
    }

    /// The working sessions that changed. Week 10 (46 to 50) is the block's scheduled deload, which the refresh re-sizes from the latest
    /// working loads after every finish, in both styles: it is not where a finished session's loads are carried.
    private func targets(_ changes: [String: (before: [Double], after: [Double])]) -> [Int] {
        Set(changes.keys.compactMap { Int($0.split(separator: "|")[0]) }).filter { $0 < 46 }.sorted()
    }

    private func report(_ title: String, _ changes: [String: (before: [Double], after: [Double])]) {
        print("ORDER| \(title): \(changes.count) planned loads changed, in program sessions \(targets(changes))")
        for k in changes.keys.sorted() { print("ORDER|   \(k): \(changes[k]!.before.first!) -> \(changes[k]!.after.first!)") }
    }

    private func lateLowerC(finishedOn now: Date, _ style: ScheduleStyle) throws -> [Int] {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let store = try restore(style, launchedAt: now)
        let lowerC = try session(25, store)                        // planned Dec 26; the next Lower C is 30 (Jan 1), then 35 (Jan 7)
        XCTAssertEqual(lowerC.dayLabel, "Lower C"); XCTAssertEqual(lowerC.status, .planned)
        let changes = try finish(25, at: now, store)
        report("\(style) Lower C finished \(now.formatted(.iso8601.year().month().day()))", changes)
        return targets(changes)
    }

    /// The whole store as one string: every value of a full export, but the time it was made.
    private func snapshot(_ c: ModelContainer) throws -> String {
        let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ModelContext(c), directory: FileManager.default.temporaryDirectory,
                                                                  fileName: UUID().uuidString + ".json").url
        func canonical(_ v: Any) -> String {
            if let d = v as? [String: Any] { return "{" + d.keys.filter { $0 != "exportedAt" }.sorted().map { "\($0):" + canonical(d[$0]!) }.joined(separator: ",") + "}" }
            if let a = v as? [Any] {
                let parts = a.map(canonical)
                return "[" + (a.first is [String: Any] ? parts.sorted() : parts).joined(separator: "\n") + "]"
            }
            return "\(v)"
        }
        return canonical(try JSONSerialization.jsonObject(with: Data(contentsOf: url)))
    }

    /// Flexible, three days on: Today offers the Lower C not yet done, nothing is missed and nothing is written; its first set moves the
    /// block; finishing it carries to the next Lower C.
    func test_threeDaysOn_lowerCIsToday_itsFirstSetRelaysTheBlock_andItsLoadsGoToTheNextLowerC() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 28, year: 2026), cal = Calendar.current
        let store = try restore(.flexible, launchedAt: now)

        let lowerC = try session(25, store)
        XCTAssertEqual(TodaySessions.today(store.all, now: now)?.persistentModelID, lowerC.persistentModelID)
        XCTAssertEqual(SessionItemEditService.recentlyMissed(in: store.all, now: now).count, 0)
        XCTAssertEqual(SessionItemEditService.olderMissed(in: store.all, now: now).count, 0)
        XCTAssertEqual(cal.component(.day, from: lowerC.date), 26, "shown, not moved")

        // Nothing tapped: a second launch three days on leaves every value as it was.
        let untouched = try snapshot(store.container)
        StartupBackfills.run(using: store.container)
        XCTAssertEqual(try snapshot(store.container), untouched)

        let vm = SessionScreenViewModel(session: lowerC)
        XCTAssertEqual(try snapshot(store.container), untouched, "opening moves nothing")
        let ex = try XCTUnwrap(vm.exercises.first)
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: store.ctx)
        XCTAssertTrue(lowerC.hasLoggedSet)
        XCTAssertTrue(cal.isDate(lowerC.date, inSameDayAs: now))
        XCTAssertTrue(cal.isDate(try session(26, store).date, inSameDayAs: day(12, 30, year: 2026)), "Lower A, two days later")

        let rest = try (25...50).map { try session($0, store) }
        for (a, b) in zip(rest, rest.dropFirst()) {
            let gap = try XCTUnwrap(cal.dateComponents([.day], from: cal.startOfDay(for: a.date), to: cal.startOfDay(for: b.date)).day)
            XCTAssertGreaterThan(gap, 0, "program order kept at \(b.programIndex!)")
            if gap == 1 { XCTAssertNotEqual(a.dayLabel?.prefix(5), b.dayLabel?.prefix(5), "consecutive days at \(b.programIndex!)") }
        }
        print("ORDER| re-laid: " + rest.map { "\($0.programIndex!) \($0.dayLabel!) \($0.date.formatted(.iso8601.year().month().day()))" }.joined(separator: "; "))

        XCTAssertEqual(targets(try finish(25, at: now, store)), [30], "the next Lower C in order")
        let after = try ModelContext(store.container).fetch(FetchDescriptor<Session>())
        XCTAssertEqual(TodaySessions.today(after, now: now)?.programIndex, 26)
    }

    /// Three days late, after Lower A's planned date (Dec 28) and before the next Lower C: both styles write Jan 1.
    func test_lowerCFinishedThreeDaysLate_goesToTheNextLowerC() throws {
        XCTAssertEqual(try lateLowerC(finishedOn: day(12, 29, year: 2026), .flexible), [30])
        XCTAssertEqual(try lateLowerC(finishedOn: day(12, 29, year: 2026), .fixed), [30])
    }

    /// A week late, after the next Lower C's own date: Fixed days writes one further out, Flexible still writes the next in order.
    func test_lowerCFinishedAWeekLate_stillGoesToTheNextLowerC_onFlexible() throws {
        XCTAssertEqual(try lateLowerC(finishedOn: day(1, 2, year: 2027), .flexible), [30])
        XCTAssertEqual(try lateLowerC(finishedOn: day(1, 2, year: 2027), .fixed), [35])
    }

    // MARK: Suggest's advice about the switch

    func test_switch_suggestRecommendsIt_forHerProgram_notForMarks_andNeverTurnsItOn() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        for (backup, index, advice) in [("EP_ANGELA_1225", 25, RestPatternSuggestion.switchAdvice as String?), ("EP_MARK_1225", 3, nil)] {
            let store = try restore(.flexible, launchedAt: now, backup: backup)
            let meso = try XCTUnwrap(try session(index, store).meso)
            let suggestion = try XCTUnwrap(RestPatternSuggestion.suggest(for: meso, context: store.ctx))
            XCTAssertEqual(suggestion.switchAdvice, advice, backup)
            XCTAssertNil(meso.noBackToBackHalves, backup); XCTAssertFalse(store.ctx.hasChanges, backup)
        }
    }

    // MARK: Her block with "No same body half on back-to-back days" on

    private func switchedOn(_ now: Date) throws -> Store {
        let store = try restore(.flexible, launchedAt: now)
        try session(25, store).meso?.noBackToBackHalves = true; try store.ctx.save()
        return store
    }

    private func layout(_ store: Store) -> String {
        let cal = Calendar.current
        return store.all.filter { ($0.programIndex ?? 0) >= 25 && $0.meso?.status == .active }.sorted { $0.programIndex! < $1.programIndex! }
            .map { let c = cal.dateComponents([.month, .day], from: $0.date); return "\($0.programIndex!):\(c.month!)/\(c.day!)" }.joined(separator: " ")
    }

    /// Lower B and Lower C share only about 41% of their work: only the switch keeps them apart.
    func test_switch_herBlock_lowerBAndLowerC_conflictOnlyWithItOn() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        for on in [true, false] {
            let store = try on ? switchedOn(now) : restore(.flexible, launchedAt: now)
            let days = RestPatternSuggestion.days(context: store.ctx)
            let b = days(try session(28, store)), c = days(try session(30, store))
            XCTAssertEqual([try session(28, store).dayLabel, try session(30, store).dayLabel], ["Lower B", "Lower C"])
            XCTAssertLessThan(b.shared(with: c), RestPatternSuggestion.sharedWork)
            XCTAssertEqual(b.conflicts(with: c, keepingHalvesApart: on), on)
            pin(now)
            BlockReschedule.followFirstSet(of: try session(28, store), context: store.ctx, now: now)
            try session(28, store).items[0].actualReps = [8]
            let asked = BlockReschedule.startQuestion(for: try session(30, store), context: store.ctx, now: day(12, 27, year: 2026))
            XCTAssertEqual(asked, on ? "Lower B was yesterday. Start anyway?" : nil)
            XCTAssertTrue(layout(store).hasPrefix(on ? "25:12/28 26:12/30 27:12/31 28:12/26" : "25:12/27 26:12/29 27:12/30 28:12/26"), layout(store))
        }
    }

    func test_switch_herBlock_whicheverSessionIsDoneEarly_twoLowerOrTwoUpperDaysNeverLandTogether() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026), cal = Calendar.current
        for early in 25...35 {
            let store = try switchedOn(now)
            pin(now)
            let started = try session(early, store)
            BlockReschedule.followFirstSet(of: started, context: store.ctx, now: now)
            let days = RestPatternSuggestion.days(context: store.ctx)
            let line = [started] + (25...50).filter { $0 != early }.compactMap { n in store.all.first { $0.programIndex == n && $0.meso?.status == .active } }
            for (a, b) in zip(line, line.dropFirst()) {
                let gap = try XCTUnwrap(cal.dateComponents([.day], from: cal.startOfDay(for: a.date), to: cal.startOfDay(for: b.date)).day)
                XCTAssertGreaterThan(gap, 0)
                if gap == 1 { XCTAssertNotEqual(days(a).region, days(b).region, "\(early) early: \(a.dayLabel!) then \(b.dayLabel!)") }
            }
        }
    }

    // MARK: The Flexible rules on Mark's block

    /// His upper days are a push and a pull: the same half of the body, but little of the same work.
    func test_rules_marksBlock_aPullTheDayAfterAPush_isNotAskedAbout() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        let store = try restore(.flexible, launchedAt: now, backup: "EP_MARK_1225")
        let pushA = try session(1, store), pullA = try session(3, store)
        XCTAssertEqual([pushA.dayLabel, pullA.dayLabel], ["Push A", "Pull A"]); XCTAssertEqual(pushA.status, .completed)
        XCTAssertNil(BlockReschedule.startQuestion(for: pullA, context: store.ctx, now: now), "Pull A the day after Push A")

        for (index, date) in [(2, now), (3, day(12, 27, year: 2026))] {
            let s = try session(index, store)
            BlockReschedule.followFirstSet(of: s, context: store.ctx, now: date)
            s.items[0].actualReps = [8]
        }
        XCTAssertEqual(try session(4, store).dayLabel, "Push B")
        XCTAssertNil(BlockReschedule.startQuestion(for: try session(4, store), context: store.ctx, now: day(12, 28, year: 2026)), "Push B the day after Pull A")
    }

    func test_rules_marksBlock_withTheSwitchOn_theQuestionAppears() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        let store = try restore(.flexible, launchedAt: now, backup: "EP_MARK_1225")
        let pullA = try session(3, store)
        pullA.meso?.noBackToBackHalves = true; try store.ctx.save()
        XCTAssertEqual(BlockReschedule.startQuestion(for: pullA, context: store.ctx, now: now), "Push A was yesterday. Start anyway?")
    }

    func test_rules_marksBlock_theLayoutIsHisStoredPattern_withNoRestAddedBetweenPushAndPull() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026), cal = Calendar.current
        func dates(_ indices: [Int], _ store: Store) throws -> [String] {
            try indices.map { let c = cal.dateComponents([.month, .day], from: try session($0, store).date); return "\(c.month!)/\(c.day!)" }
        }
        var store = try restore(.flexible, launchedAt: now, backup: "EP_MARK_1225")
        XCTAssertEqual(try session(2, store).meso?.dayGaps, [1, 1, 1, 1, 1, 2])
        BlockReschedule.followFirstSet(of: try session(2, store), context: store.ctx, now: now)
        XCTAssertEqual(try dates(Array(2...9), store), ["12/26", "12/27", "12/28", "12/29", "12/30", "1/1", "1/2", "1/3"], "the stored pattern")

        // Push B first, Pull A passed over: a pull the day after a push needs no rest added.
        store = try restore(.flexible, launchedAt: now, backup: "EP_MARK_1225")
        try session(2, store).items[0].actualReps = [8]; try session(2, store).status = .completed
        try session(2, store).date = day(12, 24, year: 2026); try store.ctx.save()
        BlockReschedule.followFirstSet(of: try session(4, store), context: store.ctx, now: now)
        XCTAssertEqual(try dates([4, 3], store), ["12/26", "12/27"], "Push B, then Pull A")

        // Restore rest days, with Push A yesterday: Pull A is today, not a day later.
        store = try restore(.flexible, launchedAt: now, backup: "EP_MARK_1225")
        try session(2, store).items[0].actualReps = [8]; try session(2, store).status = .completed
        try session(2, store).date = day(12, 24, year: 2026); try session(3, store).date = now; try store.ctx.save()
        let plan = BlockReschedule.planRestore(try XCTUnwrap(try session(3, store).meso), context: store.ctx, now: now)
        let first = try XCTUnwrap(plan.moves.first { $0.session.programIndex == 3 })
        XCTAssertEqual(cal.component(.day, from: first.newDate), 26)
    }

    // MARK: The Flexible rules on her block

    /// Upper B was trained Dec 25 and Lower C is next. A lower day the day after a lower day asks; her own next session does not.
    func test_rules_herBlock_asksOnlyWhereThePatternOrTheHalfSays() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        let store = try restore(.flexible, launchedAt: now)
        func ask(_ index: Int, on date: Date) throws -> String? {
            BlockReschedule.startQuestion(for: try session(index, store), context: store.ctx, now: date)
        }
        XCTAssertNil(try ask(25, on: now), "Lower C the day after Upper B")
        XCTAssertEqual(try ask(27, on: now), "Upper B was yesterday. Start anyway?", "Upper A the day after Upper B")

        pin(now)
        let vm = SessionScreenViewModel(session: try session(25, store))
        vm.handleSetLogged(exerciseID: try XCTUnwrap(vm.exercises.first).id, setIndex: 1, context: store.ctx)
        XCTAssertEqual(try ask(26, on: day(12, 27, year: 2026)), "Lower C was yesterday. Start anyway?", "a rest day follows Lower C")
        XCTAssertNil(try ask(26, on: day(12, 28, year: 2026)))
    }

    /// Any session of the next two weeks done early: no two similar days land together afterwards, the passed-over ones included.
    func test_rules_herBlock_whicheverSessionIsDoneEarly_similarDaysStayApart() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026), cal = Calendar.current
        for early in 25...35 {
            let store = try restore(.flexible, launchedAt: now)
            pin(now)
            let started = try session(early, store)
            BlockReschedule.followFirstSet(of: started, context: store.ctx, now: now)
            let similar = RestPatternSuggestion.days(context: store.ctx)
            let line = [started] + (25...50).filter { $0 != early }.compactMap { n in store.all.first { $0.programIndex == n } }
            for (a, b) in zip(line, line.dropFirst()) {
                let gap = try XCTUnwrap(cal.dateComponents([.day], from: cal.startOfDay(for: a.date), to: cal.startOfDay(for: b.date)).day)
                XCTAssertGreaterThan(gap, 0, "\(early) early: \(a.programIndex!) then \(b.programIndex!)")
                if gap == 1 { XCTAssertFalse(similar(a).conflicts(with: similar(b), keepingHalvesApart: false), "\(early) early: \(a.dayLabel!) and \(b.dayLabel!) at \(a.programIndex!), \(b.programIndex!)") }
            }
        }
    }

    /// Repeating "Athletic" onto the day of her next Lower C: it takes the day, Lower C stays next and its plan is untouched.
    func test_rules_herBlock_anAddedSessionTakesAPlannedDay() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let now = day(12, 26, year: 2026)
        let store = try restore(.flexible, launchedAt: now)
        let lowerC = try session(25, store)
        let planned = loads(store, besides: -1), date = lowerC.date
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: store.all).first { $0.name == "Athletic" })
        let added = try AddedSessionRepeat.create(option, on: lowerC.date, week: lowerC.weekIndex, meso: lowerC.meso, in: store.ctx)
        let all = try store.ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))
        XCTAssertTrue(TodaySessions.today(all, now: now) === added)
        XCTAssertEqual(TodaySessions.upcoming(all, now: now).first?.programIndex, 25)
        XCTAssertEqual(lowerC.date, date); XCTAssertEqual(loads(store, besides: -1), planned)
        XCTAssertNil(BlockReschedule.startQuestion(for: added, context: store.ctx, now: now), "added sessions are neutral")
    }

    /// Weeks 5 to 7, finished in an order the calendar never had, on days long past their own dates.
    func test_outOfCalendarOrder_everyLoadLandsOnTheNextSameDaySession() throws {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let store = try restore(.flexible, launchedAt: day(1, 8, year: 2027))
        // Program order is 25 Lower C (wk 5), 26-30 week 6 (Lower A, Upper A, Lower B, Upper B, Lower C), 31-35 week 7.
        let order = [26, 31, 25, 29, 27, 30, 28, 32]
        var written: [Int] = []
        for (n, index) in order.enumerated() {
            let changes = try finish(index, at: day(1, 8 + n, year: 2027), store)
            report("finished \(index)", changes)
            XCTAssertEqual(targets(changes), [index + 5], "after \(index)")
            written += targets(changes)
        }
        XCTAssertEqual(written.count, Set(written).count, "no session written twice")
        XCTAssertEqual(written.sorted(), order.map { $0 + 5 }.sorted())
    }
}

/// A skip hands what the last finished session had written there to the next unstarted session. Week 1 is finished and has written week 2.
@MainActor
class SkipHandForwardTestCase: FlexibleOrderTestCase {

    typealias Written = (b: Block, coach: Double)

    func written(_ style: ScheduleStyle = .fixed, wave: String? = nil) throws -> Written {
        let b = try make(style, wave: wave)
        pin(at(12, 8, 9))
        PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.done, now: at(12, 7, 13))
        try b.ctx.save()
        let coach = b.first.items[0].suggestedLoad
        XCTAssertGreaterThan(coach, 100, "the coach wrote week 2")
        for s in [b.done, b.first, b.second, b.next] { s.items[0].updatedAt = at(12, 1) }     // as a block's own items: set up before it began
        try b.ctx.save()
        return (b, coach)
    }

    func skip(_ s: Session, _ b: Block) throws { try SessionItemEditService.skip(s, now: at(12, 8, 9), in: b.ctx) }
    func loads(_ sessions: Session...) -> [Double] { sessions.map { $0.items[0].suggestedLoad } }
}

@MainActor
final class SkipHandForwardTests: SkipHandForwardTestCase {

    func test_skip_handsTheCoachsLoadToTheNextSession_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let (b, coach) = try written(style)
            try skip(b.first, b)
            XCTAssertEqual(loads(b.second, b.next), [coach, 100], "\(style)")
            XCTAssertEqual(b.second.items[0].plannedLoadsBySet, [coach, coach, coach], "\(style)")
        }
    }

    /// A fixed-load lift's plan is handed forward like any other: the load last used moves to the next session.
    func test_skip_handsAFixedLoadOnToo_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            pin(at(12, 8, 9))
            let profile = UserProfile()
            profile.setProgressionExempt(true, exerciseId: b.done.items[0].exerciseId)
            b.ctx.insert(profile)
            b.first.items[0].suggestedLoad = 100; b.first.items[0].plannedLoadsBySet = [100, 100, 100]
            PlanMemoryEngine(context: b.ctx).carryForwardPlans(from: b.done, now: at(12, 7, 13))
            XCTAssertEqual(loads(b.first), [110], "\(style)")
            for s in [b.done, b.first, b.second, b.next] { s.items[0].updatedAt = at(12, 1) }
            try b.ctx.save()
            try skip(b.first, b)
            XCTAssertEqual(loads(b.second, b.next), [110, 100], "\(style)")
        }
    }

    func test_nothingLogged_skip_handsItOnToo() throws {
        let (b, coach) = try written()
        try SessionItemEditService.skipUnlogged(b.first, now: at(12, 14, 9), in: b.ctx)
        XCTAssertEqual(loads(b.second), [coach])
    }

    func test_theLaunchPassThatFinishesAnAllSkippedSession_handsItOn() throws {
        let (b, coach) = try written()
        done(b.first.items[0], reps: nil)
        b.first.status = .inProgress; b.first.completedAt = at(12, 14, 12)
        try b.ctx.save()
        UnfinishedSessionAutoFinish.run(in: b.ctx, now: at(12, 15, 9))
        XCTAssertNotNil(b.first.skippedAt)
        XCTAssertEqual(loads(b.second), [coach])
    }

    func test_twoSkipsInARow_moveItOnTwice_inEitherOrder() throws {
        let (b, coach) = try written()
        try skip(b.first, b)
        try skip(b.second, b)
        XCTAssertEqual(loads(b.next), [coach])

        let (c, again) = try written()
        c.first.items[0].suggestedLoad = 95                        // changed since: a skip further on must not rewrite it
        try skip(c.second, c)                                      // not holding anything yet: nothing to move
        XCTAssertEqual(loads(c.first, c.next), [95, 100])
        try skip(c.first, c)
        XCTAssertEqual(loads(c.next), [again])
    }

    func test_aStartedTarget_isLeftAlone() throws {
        let (b, _) = try written()
        b.second.items[0].actualReps = [8, 0, 0]; b.second.status = .inProgress
        try skip(b.first, b)
        XCTAssertEqual(loads(b.second, b.next), [100, 100])
    }

    func test_aReducedSession_isNotTheSource() throws {
        let (b, coach) = try written()
        let reduced = session(b.ctx, b.meso, at(12, 9, 12), item(60), status: .completed)
        done(reduced.items[0], reps: 8, load: 60); reduced.completedAt = reduced.date; reduced.isReduced = true
        try b.ctx.save()
        try skip(b.first, b)
        XCTAssertEqual(loads(b.second), [coach])
    }

    /// An A/B rotation: the last finished session of the day is a B week, and the skipped one an A week.
    func test_theSourceIsTheLastFinishedOfTheSameLetter() throws {
        let (b, coach) = try written(wave: "a")                    // week 2 holds week 1's (A)
        XCTAssertEqual(loads(b.first), [coach])
        b.first.items[0].waveRaw = "b"
        b.second.items[0].suggestedLoad = coach; b.second.items[0].plannedLoadsBySet = [coach, coach, coach]
        b.next.items[0].waveRaw = "a"
        try finish(b.first, on: 14, in: b.ctx)                     // week 2 done, B
        try skip(b.second, b)
        XCTAssertEqual(loads(b.next), [coach])
    }

    func test_aHandEditedTarget_isLeftAlone() throws {
        for load in [100.0, 0] {                                   // with a load, and emptied by hand
            let (b, _) = try written()
            let item = b.second.items[0]
            item.suggestedLoad = load; item.plannedLoadsBySet = [load, load, load]; item.planEdited = true
            try skip(b.first, b)
            XCTAssertEqual(loads(b.second, b.next), [load, 100])
        }
    }

    func test_withNoFinishedSessionOfThatDayAndLetter_nothingMoves() throws {
        let (b, _) = try written(wave: "a")
        b.second.items[0].waveRaw = "b"; b.next.items[0].waveRaw = "b"
        try skip(b.second, b)
        XCTAssertEqual(loads(b.second, b.next), [100, 100])

        let c = try make(.fixed)
        c.done.status = .planned; c.done.completedAt = nil
        try skip(c.second, c)
        XCTAssertEqual(loads(c.second, c.next), [100, 100])
    }

    /// Another day trained the lift after the source finished: a target written since then is left, one not written since is not.
    func test_aTargetAlreadyWrittenFromLaterWork_isLeftAlone() throws {
        for (writtenAfter, keeps) in [(true, true), (false, false)] {
            let (b, coach) = try written()
            let other = session(b.ctx, b.meso, at(12, 9, 12), label: "Upper B", item(120), status: .completed)
            done(other.items[0], reps: 8, load: 120); other.completedAt = other.date
            b.second.items[0].updatedAt = writtenAfter ? at(12, 10) : at(12, 1)
            try b.ctx.save()
            try skip(b.first, b)
            XCTAssertEqual(loads(b.second), [keeps ? 100 : coach])
        }
    }

    /// A pain mark stays on the skipped session's rows (`skipUnlogged`); the load it holds is not moved past it.
    func test_aPainMarkOnTheSkippedSession_holds() throws {
        let (b, _) = try written()
        done(b.first.items[0], reps: nil)
        b.first.items[0].setFeedbackBySet = [SetFeedback.pain.rawValue, "", ""]
        try SessionItemEditService.skipUnlogged(b.first, now: at(12, 14, 9), in: b.ctx)
        XCTAssertNotNil(b.first.skippedAt)
        XCTAssertEqual(loads(b.second), [100])
    }

    /// Week 3 moved to Dec 30, past week 4: Fixed days hands on by date, Flexible by program order.
    func test_outOfDateOrder_theProgramDecidesOnFlexible() throws {
        for (style, held) in [(ScheduleStyle.fixed, 1), (.flexible, 0)] {
            let (b, coach) = try written(style)
            b.second.date = at(12, 30, 12)
            try b.ctx.save()
            try skip(b.first, b)
            var expected = [100.0, 100]; expected[held] = coach
            XCTAssertEqual(loads(b.second, b.next), expected, "\(style)")
        }
    }
}

@MainActor
final class SkippedPredecessorRefreshTests: SkipHandForwardTestCase {

    private func changes(_ b: Block, at now: Date) -> [Int] {
        PlaceholderRefresh.plan(in: b.ctx, now: now).filter { !$0.noteOnly }.map(\.session.weekIndex).sorted()
    }

    func test_theHandedLoadStands_onceTheSkippedDayHasPassed() throws {
        for style in ScheduleStyle.allCases {
            let (b, coach) = try written(style)
            try skip(b.first, b)
            XCTAssertEqual(changes(b, at: at(12, 16, 9)), [], "\(style)")
            XCTAssertEqual(loads(b.second), [coach], "\(style)")
        }
    }

    func test_twoSkippedInARow_areBothLookedPast() throws {
        let (b, _) = try written()
        try skip(b.first, b)
        try skip(b.second, b)
        XCTAssertEqual(changes(b, at: at(12, 23, 9)), [])
    }

    func test_aPainMarkOnASkippedSession_stillHolds() throws {
        let b = try make(.fixed)
        done(b.first.items[0], reps: nil)
        b.first.items[0].setFeedbackBySet = [SetFeedback.pain.rawValue, "", ""]
        b.first.skippedAt = now
        b.second.items[0].suggestedLoad = 0; b.second.items[0].plannedLoadsBySet = [0, 0, 0]
        try b.ctx.save()
        XCTAssertFalse(changes(b, at: at(12, 16, 9)).contains(3), "week 3 gets nothing from before the pain mark")
    }
}

/// The two Dec 25 backups, as imported and launched. TEST_RUNNER_EP_MARK_1225 and TEST_RUNNER_EP_ANGELA_1225.
@MainActor
final class SkipHandForwardBackupTests: XCTestCase {

    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!

    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() {
        sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() }
        super.tearDown()
    }

    private func at(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func pin(_ now: Date) { SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now } }

    private func launch(_ env: String, at now: Date) throws -> ModelContainer {
        guard let path = ProcessInfo.processInfo.environment[env] else { throw XCTSkip("set TEST_RUNNER_\(env)") }
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
        pin(now)
        let c = try BackupTestSupport.makeContainer()
        keep.append(c)
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        StartupBackfills.run(using: c)
        return c
    }

    private func session(_ day: String, on date: (Int, Int, Int), _ ctx: ModelContext) throws -> Session {
        try XCTUnwrap(try ctx.fetch(FetchDescriptor<Session>()).first {
            let d = Calendar.current.dateComponents([.year, .month, .day], from: $0.date)
            return $0.dayLabel == day && $0.meso?.status == .active && (d.year, d.month, d.day) == (date.0, date.1, date.2)
        })
    }

    private func loads(_ s: Session) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: s.items.map { ($0.exerciseId, $0.suggestedLoad) })
    }

    func test_mark_skippingJan8_movesDec25sLoadsToJan22_andTheNextLaunchChangesNothing() throws {
        let export = at(2026, 12, 25, 20)
        let c = try launch("EP_MARK_1225", at: export)
        let ctx = ModelContext(c)
        let jan22 = try session("Push A", on: (2027, 1, 22), ctx)
        XCTAssertEqual(loads(jan22)["cable_tricep_rope_pushdown"], 92.5)
        XCTAssertEqual(loads(jan22)["incline_rear_delt_fly"], 47.5)

        let skipped = try session("Push A", on: (2027, 1, 8), ctx)
        let planned = loads(skipped)
        try SessionItemEditService.skip(skipped, now: export, in: ctx)
        XCTAssertEqual(loads(jan22)["cable_tricep_rope_pushdown"], 100)
        XCTAssertEqual(loads(jan22)["incline_rear_delt_fly"], 50)
        XCTAssertEqual(loads(jan22), planned, "every load the skipped session held")

        for day in [26, 40] {                                      // the next day, and once Jan 8 is behind
            pin(at(2026, 12, day, 9))
            StartupBackfills.run(using: c)
            XCTAssertEqual(loads(try session("Push A", on: (2027, 1, 22), ModelContext(c))), planned, "Dec \(day)")
        }
    }

    /// Every session of the block still to do, in both styles: skipped, then undone, the export is what it was.
    private func skipThenUndoEverySession(_ env: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let export = at(2026, 12, 25, 20)
        let c = try launch(env, at: export)
        let ctx = ModelContext(c)
        let meso = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        for style in ScheduleStyle.allCases {
            meso.scheduleStyle = style.rawValue
            try ctx.save()
            let before = try BackupTestSupport.exportJSON(ctx) as NSDictionary
            let open = meso.sessions.filter { $0.status == .planned && $0.skippedAt == nil && SessionEditSafety.isSafeToModify($0) }
                .sorted(by: ProgramOrder.precedes)
            var moved = 0, restored = 0, kept = 0, differ: [String] = []
            for s in open {
                try SessionItemEditService.skip(s, now: export, in: ctx)
                let plan = try XCTUnwrap(SessionItemEditService.planUndoSkip(s, context: ctx, now: export))
                if !plan.restores.isEmpty { moved += 1 }
                restored += plan.restores.count; kept += plan.keeps.count
                XCTAssertTrue(try SessionItemEditService.undoSkip(s, context: ctx, now: export))
                if try BackupTestSupport.exportJSON(ctx) as NSDictionary != before { differ.append("\(s.dayLabel ?? "") \(s.date)") }
            }
            print("UNDO|\(env) \(style): \(open.count) sessions, \(moved) handed something on, \(restored) later sessions restored, \(kept) kept, \(differ.count) differ")
            XCTAssertGreaterThan(moved, 0, "control: \(style)", file: file, line: line)
            XCTAssertEqual(differ, [], "\(style)", file: file, line: line)
        }
    }

    func test_mark_skipThenUndo_leavesTheExportAsItWas() throws { try skipThenUndoEverySession("EP_MARK_1225") }
    func test_angela_skipThenUndo_leavesTheExportAsItWas() throws { try skipThenUndoEverySession("EP_ANGELA_1225") }

    func test_angela_skippingJan1_givesJan7TheCoachsLoads() throws {
        let c = try launch("EP_ANGELA_1225", at: at(2026, 12, 25, 20))
        let ctx = ModelContext(c)
        pin(at(2026, 12, 26, 18))
        let vm = SessionScreenViewModel(session: try session("Lower C", on: (2026, 12, 26), ctx))
        for ex in vm.exercises {
            for set in ex.sets where ex.isPlannedRow(set) {
                let load = Double(set.plannedLoadText).map { $0 > 0 ? LoadFormatter.number($0 + 10) : set.plannedLoadText } ?? set.plannedLoadText
                vm.updateActualLoad(exerciseID: ex.id, setIndex: set.index, text: load)
                vm.updateActualReps(exerciseID: ex.id, setIndex: set.index, text: "\(set.plannedReps)")
                vm.handleSetLogged(exerciseID: ex.id, setIndex: set.index, context: ctx)
            }
        }
        try vm.finish(using: ctx, recap: vm.buildRecap(using: ctx))

        let jan1 = try session("Lower C", on: (2027, 1, 1), ctx), jan7 = try session("Lower C", on: (2027, 1, 7), ctx)
        let coach = loads(jan1)
        XCTAssertTrue(coach.values.contains(137.5))
        XCTAssertNotEqual(loads(jan7), coach)
        try SessionItemEditService.skip(jan1, now: at(2026, 12, 26, 19), in: ctx)
        XCTAssertEqual(loads(jan7), coach)

        pin(at(2027, 1, 2, 9))                                     // Jan 1 is behind: skipped, not missed
        StartupBackfills.run(using: c)
        XCTAssertEqual(loads(try session("Lower C", on: (2027, 1, 7), ModelContext(c))), coach, "137.5 is not replaced by what was lifted")
    }
}

// MARK: - Flexible rules

/// Angela's pattern: Lower A, Upper A, Lower B, Upper B, Lower C, then a rest day. Week 1 starts Mon Dec 7, week 2 Sun Dec 13.
@MainActor
class FlexibleRulesTestCase: BlockRescheduleTestCase {
    let names = ["Lower A", "Upper A", "Lower B", "Upper B", "Lower C"]

    func rules(_ style: ScheduleStyle = .flexible, weeks: Int = 2) throws -> (ctx: ModelContext, meso: MesoBlock, s: [Session]) {
        let ctx = try context(), b = block(ctx, start: at(12, 7))
        b.scheduleStyle = style.rawValue; b.dayGaps = [1, 1, 1, 1, 2]
        var all: [Session] = []
        for w in 0..<weeks {
            for (n, name) in names.enumerated() {
                let id = name.hasPrefix("Lower") ? "bulgarian_split_squat" : "dumbbell_fly"
                let x = session(ctx, b, at(12, 7 + 6 * w + n, 12), week: w + 1, label: name, item(id: id))
                x.programIndex = all.count + 1
                all.append(x)
            }
        }
        try ctx.save()
        return (ctx, b, all)
    }

    func train(_ x: Session, on day: Int, _ ctx: ModelContext) throws {
        done(x.items[0], reps: 8); x.status = .completed; x.date = at(12, day, 12); x.completedAt = x.date
        try ctx.save()
    }
}

/// Before a session's first set: is it one the pattern or the body region says to wait with?
@MainActor
final class FlexibleStartQuestionTests: FlexibleRulesTestCase {

    private func question(_ x: Session, on day: Int, _ ctx: ModelContext) -> String? {
        BlockReschedule.startQuestion(for: x, context: ctx, now: at(12, day, 9))
    }

    func test_theSameHalfAsYesterday_asks_theOtherHalfDoesNot() throws {
        let r = try rules()
        try train(r.s[0], on: 7, r.ctx)                                    // Lower A, Monday
        XCTAssertEqual(question(r.s[2], on: 8, r.ctx), "Lower A was yesterday. Start anyway?")
        XCTAssertNil(question(r.s[1], on: 8, r.ctx), "Upper A is next in the pattern")
        XCTAssertNil(question(r.s[2], on: 9, r.ctx), "a day between")
    }

    func test_thePatternsRestDay_isAskedAbout_thoughTheHalfDiffers() throws {
        let r = try rules()
        try train(r.s[4], on: 11, r.ctx)                                   // Lower C: a rest day follows it
        XCTAssertEqual(question(r.s[6], on: 12, r.ctx), "Lower C was yesterday. Start anyway?", "Upper A on the rest day")
        XCTAssertNil(question(r.s[6], on: 13, r.ctx))
    }

    func test_aSecondSessionTheSameDay_breaksThePattern() throws {
        let r = try rules()
        try train(r.s[0], on: 7, r.ctx)
        XCTAssertEqual(question(r.s[1], on: 7, r.ctx), "Lower A was today. Start anyway?")
    }

    func test_addedSessions_areNeutral() throws {
        let r = try rules()
        let added = session(r.ctx, r.meso, at(12, 7, 12), label: "Athletic", item(id: "bulgarian_split_squat"))
        try train(added, on: 7, r.ctx)
        XCTAssertNil(question(r.s[0], on: 8, r.ctx), "an added session yesterday counts for nothing")
        try train(r.s[0], on: 8, r.ctx)
        let another = session(r.ctx, r.meso, at(12, 9, 12), label: "Athletic", item(id: "bulgarian_split_squat"))
        try r.ctx.save()
        XCTAssertNil(question(another, on: 9, r.ctx), "an added session is never asked about")
    }

    func test_fixedDays_andASessionAlreadyUnderWay_areNeverAsked() throws {
        let fixed = try rules(.fixed)
        try train(fixed.s[0], on: 7, fixed.ctx)
        XCTAssertNil(question(fixed.s[2], on: 8, fixed.ctx))
        let r = try rules()
        try train(r.s[0], on: 7, r.ctx)
        r.s[2].items[0].actualReps = [8, 0, 0]; try r.ctx.save()
        XCTAssertNil(question(r.s[2], on: 8, r.ctx), "asked before the first set only")
    }

    /// The real screen: Log asks and stores nothing; "Start anyway" logs the set.
    func test_theScreen_logAsksFirst_andStartAnywayLogs() async throws {
        let r = try rules()
        try train(r.s[0], on: 7, r.ctx)
        pin(at(12, 8, 9))
        let window = try show(SessionView(viewModel: SessionScreenViewModel(session: r.s[2])).modelContext(r.ctx))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("Log") { self.button("Log", in: window) != nil }
        XCTAssertTrue(button("Log", in: window)!.accessibilityActivate())
        try await until("the question") { self.element("Lower A was yesterday. Start anyway?", in: window) != nil }
        XCTAssertFalse(r.s[2].hasLoggedSet, "nothing is stored while it asks")
        XCTAssertEqual(d(r.s[2].date), "12/9", "and nothing moves")
        // A system alert's button can't be pressed by accessibility from inside the app: run its action.
        let alert = try XCTUnwrap(window.rootViewController?.presentedViewController as? UIAlertController)
        XCTAssertEqual(Set(alert.actions.compactMap(\.title)), ["Start anyway", "Cancel"])
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let action = try XCTUnwrap(alert.actions.first { $0.title == "Start anyway" })
        let block = try XCTUnwrap(action.value(forKey: "handler"))
        unsafeBitCast(block as AnyObject, to: Handler.self)(action)
        try await until("the set") { r.s[2].hasLoggedSet }
        XCTAssertEqual(d(r.s[2].date), "12/8")
    }

    /// The element whose label is exactly `text`.
    private func button(_ text: String, in window: UIWindow) -> NSObject? {
        var roots: [NSObject] = [], top = window.rootViewController
        while let vc = top { roots.append(vc.view); top = vc.presentedViewController }
        var seen = Set<ObjectIdentifier>()
        func find(_ o: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(o)).inserted else { return nil }
            if o.isAccessibilityElement, o.accessibilityLabel == text { return o }
            for c in (o.accessibilityElements as? [NSObject] ?? []) + ((o as? UIView)?.subviews ?? []) { if let hit = find(c) { return hit } }
            return nil
        }
        for root in roots.reversed() { if let hit = find(root) { return hit } }
        return nil
    }
}

/// Following a session never puts two similar days together that the pattern did not.
@MainActor
final class FlexibleLayoutRegionTests: FlexibleRulesTestCase {

    private func first(_ x: Session, on day: Int, _ ctx: ModelContext) {
        BlockReschedule.followFirstSet(of: x, context: ctx, now: at(12, day, 9))
        x.items[0].actualReps = [8, 0, 0]
    }

    /// Lower A, Upper A done; Lower B done; then Lower C early, ahead of Upper B: Upper B is still next in line.
    func test_doingASessionEarly_leavesTheSkippedOverOneNext_withTheOtherHalfRule() throws {
        let r = try rules()
        for (n, day) in [(0, 7), (1, 8), (2, 9)] { try train(r.s[n], on: day, r.ctx) }
        first(r.s[4], on: 10, r.ctx)                                          // Lower C, a day early
        XCTAssertEqual(days(Array(r.s[3...6])), ["12/11", "12/10", "12/13", "12/14"], "Upper B the day after; Lower A after it")
    }

    /// Lower B already done early, then Upper A: without the rule, Upper B would land the next day.
    func test_aFilledSlotBetween_doesNotPutTwoUpperDaysTogether() throws {
        let r = try rules()
        try train(r.s[0], on: 6, r.ctx); try train(r.s[2], on: 7, r.ctx)      // Lower A, and Lower B early
        first(r.s[1], on: 8, r.ctx)                                           // Upper A
        XCTAssertEqual(d(r.s[3].date), "12/10", "Upper B keeps a day between: the pattern's Lower B is already done")
        XCTAssertEqual(d(r.s[4].date), "12/11")
    }

    func test_thePatternsOwnNeighbours_keepThePatternsSpacing() throws {
        let r = try rules()
        r.meso.dayGaps = [1, 1, 1, 1, 2]
        for x in [r.s[3], r.s[8]] { x.items[0].exerciseId = "bulgarian_split_squat" }        // Upper B trains legs: Lower B, Upper B, Lower C all lower
        try r.ctx.save()
        first(r.s[0], on: 7, r.ctx)
        XCTAssertEqual(days(Array(r.s[1...4])), ["12/8", "12/9", "12/10", "12/11"], "the pattern itself puts them together")
    }

    func test_restoreRestDays_keepsTheHalvesApart_onFlexibleOnly() throws {
        for (style, expected) in [(ScheduleStyle.flexible, "12/10"), (.fixed, "12/9")] {
            let r = try rules(style)
            try train(r.s[0], on: 4, r.ctx); try train(r.s[2], on: 5, r.ctx)      // Lower A and Lower B done: Upper A, Upper B are left
            let p = BlockReschedule.planRestore(r.meso, context: r.ctx, now: at(12, 8, 9))
            XCTAssertEqual(Array(new(p).prefix(2)), ["12/8", expected], "\(style)")
        }
    }

    func test_restoreRestDays_countsTheSessionTrainedTheDayBefore_onFlexibleOnly() throws {
        for (style, expected) in [(ScheduleStyle.flexible, "12/9"), (.fixed, "12/8")] {
            let r = try rules(style)
            try train(r.s[1], on: 6, r.ctx); try train(r.s[0], on: 7, r.ctx)      // Upper A, then Lower A yesterday
            r.s[2].date = at(12, 8, 12); try r.ctx.save()                         // Lower B is dated today
            let p = BlockReschedule.planRestore(r.meso, context: r.ctx, now: at(12, 8, 9))
            XCTAssertEqual(new(p).first, expected, "\(style)")
        }
    }

    func test_fixedDays_areNotLaidOut() throws {
        let r = try rules(.fixed)
        let before = days(r.s)
        first(r.s[1], on: 8, r.ctx)
        XCTAssertEqual(days(r.s), before)
    }
}

/// A day that holds only an unstarted session of a Flexible block's program still takes a session the lifter adds or repeats.
@MainActor
final class FlexibleAddOnAPlannedDayTests: FlexibleRulesTestCase {

    private func taken(_ x: Session, _ ctx: ModelContext) throws -> Bool {
        AddedSessionRepeat.isTaken(x.date, by: try ctx.fetch(FetchDescriptor<Session>()), calendar: cal)
    }

    func test_anUnstartedPlannedSession_doesNotHoldItsDay_onFlexibleOnly() throws {
        for (style, holds) in [(ScheduleStyle.flexible, false), (.fixed, true)] {
            let r = try rules(style)
            XCTAssertEqual(try taken(r.s[1], r.ctx), holds, "\(style)")
        }
    }

    func test_aStartedDoneOrAddedSession_stillHoldsItsDay() throws {
        let r = try rules()
        try train(r.s[0], on: 7, r.ctx)
        XCTAssertTrue(try taken(r.s[0], r.ctx), "done")
        r.s[1].items[0].actualReps = [8, 0, 0]; r.s[1].status = .inProgress
        let added = session(r.ctx, r.meso, at(12, 20, 12), label: "Athletic", item())
        r.s[2].meso?.status = .draft
        try r.ctx.save()
        XCTAssertTrue(try taken(r.s[1], r.ctx), "under way")
        XCTAssertTrue(try taken(added, r.ctx), "one added session a day")
        XCTAssertTrue(try taken(r.s[2], r.ctx), "a block not yet active keeps its days")
    }

    func test_repeatingOntoAPlannedDay_addsIt_leavesThePlannedOne_andTodayShowsTheAdded() throws {
        let r = try rules()
        let athletic = session(r.ctx, r.meso, at(12, 3, 12), label: "Athletic", item(id: "bench_press"))
        try train(athletic, on: 3, r.ctx)
        try train(r.s[0], on: 7, r.ctx)
        let planned = r.s[1], date = planned.date
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try r.ctx.fetch(FetchDescriptor<Session>())).first)
        let added = try AddedSessionRepeat.create(option, on: planned.date, week: 1, meso: r.meso, in: r.ctx)
        XCTAssertEqual(planned.date, date, "the planned one is not moved")
        XCTAssertEqual(planned.status, .planned); XCTAssertNil(planned.skippedAt)
        let all = try r.ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))
        XCTAssertTrue(TodaySessions.today(all, now: at(12, 8, 9)) === added, "the added one takes the day")
        XCTAssertEqual(TodaySessions.upcoming(all, now: at(12, 8, 9)).first?.persistentModelID, planned.persistentModelID, "and the planned one is next in line")
        try train(added, on: 8, r.ctx)
        let after = try r.ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))
        XCTAssertTrue(TodaySessions.today(after, now: at(12, 9, 9)) === planned)
    }
}

/// The question and the layout use Suggest's test: the same half of the body AND about half or more of the same muscle work.
@MainActor
final class FlexibleSimilarDayTests: FlexibleRulesTestCase {

    private func set(_ x: Session, _ ids: [String], _ ctx: ModelContext) throws {
        x.items[0].exerciseId = ids[0]
        for id in ids.dropFirst() { let i = item(id: id); i.order = 2; x.items.append(i) }
        try ctx.save()
    }

    func test_theSameHalf_butLittleOfTheSameWork_isNotAskedAbout() throws {
        let r = try rules()
        try set(r.s[0], ["leg_extension"], r.ctx); try set(r.s[2], ["seated_leg_curl"], r.ctx)
        try train(r.s[0], on: 7, r.ctx)
        XCTAssertNil(BlockReschedule.startQuestion(for: r.s[2], context: r.ctx, now: at(12, 8, 9)))
    }

    func test_fullBodyDays_areNeverSimilar_evenWithTheSwitchOn() throws {
        let r = try rules()
        r.meso.noBackToBackHalves = true
        for x in [r.s[0], r.s[2]] { try set(x, ["bulgarian_split_squat", "dumbbell_fly"], r.ctx) }
        try train(r.s[0], on: 7, r.ctx)
        XCTAssertNil(BlockReschedule.startQuestion(for: r.s[2], context: r.ctx, now: at(12, 8, 9)))
    }

    func test_restoreRestDays_andSuggestForTheBlock_readTheSwitch() throws {
        let r = try rules()
        for i in [2, 7] { try set(r.s[i], ["seated_leg_curl"], r.ctx) }                            // Lower B: hamstrings; Lower A: split squats
        for i in [4, 9] { try set(r.s[i], ["leg_extension"], r.ctx) }                              // Lower C: quads, little shared with Lower B
        for i in [3, 8] { try set(r.s[i], ["seated_leg_curl"], r.ctx) }                            // Upper B's slot: hamstrings, next to Lower B
        try train(r.s[1], on: 5, r.ctx); try train(r.s[0], on: 7, r.ctx)                           // Upper A, then Lower A yesterday
        r.s[2].date = at(12, 8, 12); try r.ctx.save()
        let now = at(12, 8, 9)
        func first(_ apart: Bool?) -> String? { new(BlockReschedule.planRestore(r.meso, keepsHalvesApart: apart, context: r.ctx, now: now)).first }
        XCTAssertEqual(first(nil), "12/8", "off: little shared work with yesterday's")
        XCTAssertEqual(first(true), "12/9", "the screen's switch, on, before it is saved")
        r.meso.noBackToBackHalves = true; try r.ctx.save()
        XCTAssertEqual(first(nil), "12/9", "the block's switch")
        XCTAssertEqual(first(false), "12/8")

        let apart = try XCTUnwrap(RestPatternSuggestion.suggest(for: r.meso, keepingHalvesApart: true, context: r.ctx))
        XCTAssertEqual(RestPatternSuggestion.suggest(for: r.meso, context: r.ctx), apart, "Suggest reads the block")
        XCTAssertNotEqual(RestPatternSuggestion.suggest(for: r.meso, keepingHalvesApart: false, context: r.ctx), apart)
    }
}

/// A scheduled block and a Flexible current block: the date alone ends nothing.
@MainActor
final class FlexibleScheduledBlockTests: FlexibleOrderTestCase {
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    /// A draft due Fri Dec 18, "today" Tue Dec 22.
    private func world(_ style: ScheduleStyle) throws -> (b: Block, draft: MesoBlock, opener: Session) {
        let b = try make(style)
        let draft = MesoBlock(name: "Next", startDate: at(12, 18), status: .draft)
        b.ctx.insert(draft)
        let opener = session(b.ctx, draft, at(12, 18, 12), item(100))
        opener.programIndex = 1; opener.plannedDate = at(12, 18, 12)
        try b.ctx.save()
        return (b, draft, opener)
    }

    private func activate(_ b: Block, on day: Int = 22, ending: Bool = false) -> ScheduledBlockService.Activation {
        ScheduledBlockService.activateIfDue(context: b.ctx, now: at(12, day, 9), endingCurrent: ending)
    }

    func test_onItsDate_aFlexibleBlockWithSessionsToDo_isLeftAlone() throws {
        let w = try world(.flexible)
        let r = activate(w.b)
        XCTAssertEqual(r.outcome, .waiting)
        XCTAssertEqual(r.notice, "Next is waiting: your current block still has 3 sessions to do. It starts when they are done, or end the block to start it now.")
        XCTAssertEqual(w.draft.status, .draft); XCTAssertEqual(w.b.meso.status, .active)
        XCTAssertTrue([w.b.first, w.b.second, w.b.next].allSatisfy { $0.skippedAt == nil && $0.status == .planned })
        XCTAssertEqual(try w.b.ctx.fetch(FetchDescriptor<Session>()).count, 5, "nothing deleted")
        XCTAssertTrue(ScheduledBlockService.canEndCurrent(in: w.b.ctx, now: at(12, 22, 9)))
    }

    func test_endingTheCurrentBlock_doesNotPromiseItsSkippedSessionsAreInHistory() throws {
        let w = try world(.flexible)
        let before = try w.b.ctx.fetch(FetchDescriptor<SessionHistory>()).count
        XCTAssertEqual(activate(w.b, ending: true).outcome, .activated)
        XCTAssertEqual(try w.b.ctx.fetch(FetchDescriptor<SessionHistory>()).count, before)
        XCTAssertEqual(ScheduledBlockService.endCurrentMessage, "Its sessions not yet done are marked skipped. Nothing is deleted, and History doesn't change.")
    }

    func test_today_saysABlockIsWaiting_onlyOnceItsDateHasCome_andOnlyOnFlexible() throws {
        func line(_ w: (b: Block, draft: MesoBlock, opener: Session), on day: Int) throws -> String? {
            ScheduledBlockService.todayLine(in: try w.b.ctx.fetch(FetchDescriptor<Session>()), now: at(12, day, 9))
        }
        let w = try world(.flexible)
        XCTAssertNil(try line(w, on: 17))
        XCTAssertEqual(try line(w, on: 18), "Next is waiting: 3 sessions left in your current block.")
        w.b.first.skippedAt = now; w.b.second.skippedAt = now
        XCTAssertEqual(try line(w, on: 22), "Next is waiting: 1 session left in your current block.")
        w.b.next.status = .completed
        XCTAssertNil(try line(w, on: 22))
        XCTAssertNil(try line(try world(.fixed), on: 22))
    }

    func test_aFixedBlock_startsOnItsDate_asBefore() throws {
        let w = try world(.fixed)
        XCTAssertFalse(ScheduledBlockService.canEndCurrent(in: w.b.ctx, now: at(12, 22, 9)))
        XCTAssertEqual(activate(w.b).outcome, .activated)
        XCTAssertNotNil(w.b.first.skippedAt)
        XCTAssertEqual(w.draft.startDate, at(12, 18), "Fixed days keeps the date")
        XCTAssertEqual(try w.b.ctx.fetch(FetchDescriptor<Session>()).count, 3, "done, the skipped one and the new one")
    }

    func test_nothingOfAFlexibleBlock_isHiddenAsReplaced() throws {
        for (style, replaced) in [(ScheduleStyle.flexible, false), (.fixed, true)] {
            let w = try world(style)
            XCTAssertEqual(ScheduledBlockService.isReplaced(w.b.next, scheduledStart: at(12, 18)), replaced, "\(style)")
            XCTAssertEqual(ProgramListSessions.activeBlockFuture([w.b.first, w.b.second, w.b.next, w.opener], now: at(12, 22, 9)).contains { $0 === w.b.next }, !replaced, "\(style)")
        }
    }

    func test_endingTheBlock_skipsWhatIsLeft_deletesNothing_andMovesTheNewBlockByAWeek() throws {
        let w = try world(.flexible)
        XCTAssertEqual(activate(w.b, ending: true).outcome, .activated)
        XCTAssertEqual(w.draft.status, .active); XCTAssertEqual(w.b.meso.status, .archived)
        XCTAssertTrue([w.b.first, w.b.second, w.b.next].allSatisfy { $0.skippedAt != nil })
        XCTAssertEqual(try w.b.ctx.fetch(FetchDescriptor<Session>()).count, 5)
        XCTAssertEqual(w.draft.startDate, at(12, 25))
        XCTAssertEqual(w.opener.date, at(12, 25, 12)); XCTAssertEqual(w.opener.plannedDate, at(12, 25, 12))
    }

    func test_finishedAfterItsDate_theNewBlockStarts_movedByAWeek() throws {
        let w = try world(.flexible)
        for s in [w.b.first, w.b.second, w.b.next] { try finish(s, on: 21, in: w.b.ctx) }
        XCTAssertEqual(activate(w.b).outcome, .activated)
        XCTAssertEqual(w.draft.startDate, at(12, 25))
    }

    func test_finishedBeforeItsDate_theNewBlockKeepsItsDate() throws {
        let w = try world(.flexible)
        for s in [w.b.first, w.b.second, w.b.next] { try finish(s, on: 17, in: w.b.ctx) }
        XCTAssertEqual(activate(w.b).outcome, .activated)
        XCTAssertEqual(w.draft.startDate, at(12, 18))
    }

    func test_aStartedSession_holdsEvenWhenEnding() throws {
        let w = try world(.flexible)
        w.b.first.items[0].actualReps = [8]; w.b.first.items[0].actualLoads = [100]
        try w.b.ctx.save()
        XCTAssertTrue(ScheduledBlockService.canEndCurrent(in: w.b.ctx, now: at(12, 22, 9)), "offered, and refused on the tap")
        XCTAssertTrue(ScheduledBlockService.hasStartedSession(in: w.b.ctx))
        let r = activate(w.b, ending: true)
        XCTAssertEqual(r.outcome, .waiting)
        XCTAssertEqual(r.notice, "Finish your session in progress first: log or skip its remaining sets.")
        XCTAssertNil(w.b.second.skippedAt)
        XCTAssertEqual(w.b.meso.status, .active)
    }

    func test_aFailedSave_putsTheNewBlocksDatesBack() throws {
        struct Failure: Error {}
        let w = try world(.flexible)
        var saves = 0
        ScheduledBlockService.saveContext = { saves += 1; if saves > 1 { throw Failure() }; try $0.save() }
        defer { ScheduledBlockService.saveContext = { try $0.save() } }
        XCTAssertEqual(activate(w.b, ending: true).outcome, .failed)
        XCTAssertEqual(w.draft.startDate, at(12, 18)); XCTAssertEqual(w.opener.date, at(12, 18, 12))
        XCTAssertNil(w.b.first.skippedAt); XCTAssertEqual(w.b.meso.status, .active)
    }

    func test_aWaitingBlock_doesNotStopAFlexibleBlockFromLayingItsDays() throws {
        for (style, refused) in [(ScheduleStyle.flexible, false), (.fixed, true)] {
            let w = try world(style)
            let plan = BlockReschedule.planShift(w.b.first, days: 14, context: w.b.ctx, now: at(12, 14, 9))
            XCTAssertEqual(plan.refusal != nil, refused, "\(style) \(String(describing: plan.refusal))")
        }
    }

    func test_theWords_sayItWaits() throws {
        for (style, waits) in [(ScheduleStyle.flexible, true), (.fixed, false)] {
            let w = try world(style)
            for text in [ScheduledBlockService.startRule(for: w.draft, waitsFor: w.b.meso),
                         PreparedProgramSeeder.scheduleText(startDay: at(12, 18), context: w.b.ctx),
                         PreparedProgramSeeder.scheduleConfirmText(startDay: at(12, 18), context: w.b.ctx)] {
                XCTAssertEqual(text.contains("once your current block is finished"), waits, text)
            }
        }
    }
}

/// Loading or replacing a program over a Flexible block goes by program order, not by date. "Today" is Tue Dec 22; Dec 14 and 21 are
/// past-dated and still to do.
@MainActor
final class FlexibleProgramLoadTests: FlexibleOrderTestCase {
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    /// `next` (Dec 28) skipped, so the one future-dated session is not still to do.
    private func world(_ style: ScheduleStyle = .flexible) throws -> Block {
        let b = try make(style)
        b.next.skippedAt = at(12, 20)
        try b.ctx.save()
        return b
    }

    private func dates(_ sessions: [Session]) -> [Int] { sessions.map { cal.component(.day, from: $0.date) }.sorted() }

    func test_replacing_takesWhatIsStillToDo_whateverItsDate_andKeepsASkippedOne() throws {
        for (style, gone) in [(ScheduleStyle.flexible, [14, 21]), (.fixed, [28])] {
            let b = try world(style)
            let plan = DUPProgramReplaceService.plan(startDate: at(12, 25), context: b.ctx, now: now)
            XCTAssertEqual(dates(plan.sessionsToDelete), gone, "\(style)")
            XCTAssertEqual(plan.byProgramOrder, style == .flexible)
            XCTAssertEqual(plan.message.hasPrefix("2 sessions not yet done"), style == .flexible, plan.message)
        }
    }

    func test_aStartedSession_stopsTheReplacement_evenThoughItsDateIsPast() throws {
        let b = try world()
        b.first.items[0].actualReps = [8]; b.first.items[0].actualLoads = [100]
        try b.ctx.save()
        let plan = DUPProgramReplaceService.plan(startDate: at(12, 25), context: b.ctx, now: now)
        XCTAssertEqual(dates(plan.blockers), [14])
        XCTAssertTrue(plan.message.contains("of your current block is in progress"), plan.message)
    }

    func test_thePreparedProgram_offersToSkipEverythingStillToDo_andDeletesNone() throws {
        let b = try world()
        let plan = PreparedProgramSeeder.plan(startDate: at(12, 25), deloadFirst: false, context: b.ctx, now: now)
        XCTAssertEqual(dates(plan.toSkip), [14, 21])
        XCTAssertEqual(plan.issues, ["Your current block still has 2 sessions to do. Finish them first; nothing was changed."])
        try PreparedProgramSeeder.apply(startDate: at(12, 25), deloadFirst: false, skipping: Set(plan.toSkip.compactMap(\.id)), context: b.ctx, now: now)
        XCTAssertEqual(dates(b.meso.sessions), [7, 14, 21, 28])
        XCTAssertNotNil(b.first.skippedAt); XCTAssertNotNil(b.second.skippedAt)
    }

    func test_aMaintenanceBlock_takesWhatIsStillToDo_keepsTheRest_andItsDayFromTheDeletedOnes() throws {
        for fromSource in [true, false] {
            let b = try world()
            b.first.dayLabel = "Lower A"
            let logged = try added(b, day: 26); logged.items[0].actualReps = [8]; logged.status = .completed
            try b.ctx.save()
            if fromSource {
                try MaintenanceProgramSeeder.seed(from: b.meso, trainingWeekdays: [2, 6], totalWeeks: 1, startDate: at(12, 25), context: b.ctx)
            } else {
                try MaintenanceProgramSeeder.seedFromNewProgram(template: PPL3WeekTemplate.template, totalWeeks: 1, startDate: at(12, 25), context: b.ctx)
            }
            let all = try b.ctx.fetch(FetchDescriptor<Session>())
            let left = all.filter { $0.meso?.name == b.meso.name }
            XCTAssertEqual(dates(left), [7, 26, 28], "\(fromSource): the added one was finished, so it stays")
            if fromSource {
                let labels = Set(all.filter { $0.meso?.isMaintenance == true }.compactMap(\.dayLabel))
                XCTAssertTrue(labels.contains("Lower A"), "read before it was deleted: \(labels)")
            }
        }
    }

}

/// No maintenance load ends a block that holds a started session: it refuses and changes nothing. "Today" is Tue Dec 22.
@MainActor
final class MaintenanceRefusesStartedTests: FlexibleOrderTestCase {
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    private let message = "Finish your session in progress first: log or skip its remaining sets."

    private func load(_ b: Block, fromSource: Bool) throws {
        if fromSource {
            try MaintenanceProgramSeeder.seed(from: b.meso, trainingWeekdays: [2, 6], totalWeeks: 1, startDate: at(12, 25), context: b.ctx)
        } else {
            try MaintenanceProgramSeeder.seedFromNewProgram(template: PPL3WeekTemplate.template, totalWeeks: 1, startDate: at(12, 25), context: b.ctx)
        }
    }

    func test_aStartedSession_refusesTheLoad_andNothingChanges() throws {
        for style in ScheduleStyle.allCases {
            for fromSource in [true, false] {
                for (status, logged) in [(SessionStatus.inProgress, true), (.planned, true), (.inProgress, false)] {
                    let b = try make(style)
                    if logged { b.next.items[0].actualReps = [8]; b.next.items[0].actualLoads = [100] }
                    b.next.status = status
                    try b.ctx.save()
                    let what = "\(style) \(fromSource) \(status) \(logged)"
                    let sessions = try b.ctx.fetch(FetchDescriptor<Session>()).count
                    XCTAssertThrowsError(try load(b, fromSource: fromSource), what) { XCTAssertEqual($0.localizedDescription, message) }
                    XCTAssertEqual(try b.ctx.fetch(FetchDescriptor<Session>()).count, sessions, what)
                    XCTAssertEqual(try b.ctx.fetch(FetchDescriptor<MesoBlock>()).count, 1, what)
                    XCTAssertEqual(b.meso.status, .active, what)
                }
            }
        }
    }

    func test_onceFinished_orSkippedWithNothingLogged_theLoadGoesAhead() throws {
        for style in ScheduleStyle.allCases {
            for finish in [true, false] {
                let b = try make(style)
                b.next.status = .inProgress
                if finish {
                    b.next.items[0].actualReps = [8]; b.next.items[0].actualLoads = [100]
                    b.next.status = .completed
                } else {
                    try SessionItemEditService.skipUnlogged(b.next, in: b.ctx)
                }
                try b.ctx.save()
                XCTAssertNoThrow(try load(b, fromSource: true), "\(style) \(finish)")
                XCTAssertEqual(b.meso.status, .archived)
            }
        }
    }

    /// Replace Program (and the prepared program, which goes through it): a started session dated before the new start counts too.
    func test_replacingTheProgram_refusesOverAStartedSessionFromBeforeTheStart() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.status = .inProgress
            b.first.items[0].actualReps = [8]; b.first.items[0].actualLoads = [100]
            try b.ctx.save()
            XCTAssertThrowsError(try DUPProgramReplaceService.replacePlannedProgram(
                startDate: at(12, 25), trainingWeekdays: [2, 4, 6], context: b.ctx, template: PPL3WeekTemplate.template, now: at(12, 22))) {
                if style == .fixed { XCTAssertEqual($0.localizedDescription, message) }
            }
            XCTAssertEqual(b.meso.status, .active, "\(style)")
            XCTAssertEqual(try b.ctx.fetch(FetchDescriptor<MesoBlock>()).count, 1, "\(style)")
        }
    }

    func test_repairingAnExtension_refusesWhenOneOfItsSessionsIsStarted() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.meso.totalWeeks = 4
            b.next.items[0].actualReps = [8]; b.next.items[0].actualLoads = [100]
            try b.ctx.save()
            let before = try b.ctx.fetch(FetchDescriptor<Session>()).count
            XCTAssertThrowsError(try MaintenanceProgramSeeder.repairExtension(block: b.meso, originalWeeks: 2, additionalWeeks: 1, context: b.ctx)) {
                XCTAssertEqual($0.localizedDescription, message)
            }
            let all = try b.ctx.fetch(FetchDescriptor<Session>())
            XCTAssertEqual(all.count, before, "\(style): nothing deleted, the unlogged week 3 included")
            XCTAssertEqual(b.next.items[0].actualReps.first, 8)
            XCTAssertEqual(b.meso.totalWeeks, 4)
        }
    }
}

/// Start next meso over a Flexible block. "Today" is Tue Dec 22; Dec 14 and 21 are past-dated and still to do.
@MainActor
final class FlexibleNextMesoDateTests: FlexibleOrderTestCase {
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    private func dates(_ sessions: [Session]) -> [Int] { sessions.map { cal.component(.day, from: $0.date) }.sorted() }

    private func plan(_ b: Block, ending: Bool = true, start: Date? = nil) -> SessionItemEditService.NextMesoPlan {
        SessionItemEditService.planNextMeso(meso: b.meso, name: "Next", startDate: start ?? at(12, 25), endOldMesoNow: ending, context: b.ctx, now: now)
    }

    func test_everySessionStillToDo_isRemaining_andGoesWhenTheBlockIsEnded() throws {
        for (style, left) in [(ScheduleStyle.flexible, [14, 21, 28]), (.fixed, [28])] {
            let b = try make(style)
            XCTAssertEqual(dates(SessionItemEditService.remainingSessions(of: b.meso, now: now)), left, "\(style)")
            XCTAssertEqual(dates(plan(b).sessionsToDelete), left, "\(style)")
            XCTAssertEqual(plan(b, ending: false).refusals.contains(.oldMesoHasRemainingSessions), true)
        }
    }

    func test_theLatestSessionOfADay_isTheLatestInTheProgram_whateverItsDate() throws {
        for (style, load) in [(ScheduleStyle.flexible, "next"), (.fixed, "first")] {
            let b = try make(style)
            b.next.items[0].targetReps = 11
            b.first.date = at(12, 30, 12); b.first.items[0].targetReps = 5
            try b.ctx.save()
            let tpl = try XCTUnwrap(plan(b, start: at(12, 31)).sessions.first?.templateSession)
            XCTAssertTrue(tpl === (load == "next" ? b.next : b.first), "\(style)")
        }
    }

    func test_aSkippedSessionOfAFlexibleBlock_takesNoDayInTheNewOne() throws {
        for (style, collides) in [(ScheduleStyle.flexible, false), (.fixed, true)] {
            let b = try make(style)
            b.next.skippedAt = at(12, 20)
            try b.ctx.save()
            let p = plan(b, start: at(12, 28))
            XCTAssertEqual(p.refusals.contains(.dateCollision), collides, "\(style) \(p.refusals)")
            if !collides { XCTAssertNoThrow(try SessionItemEditService.startNextMeso(p, in: b.ctx)) }
        }
    }
}

/// The Meso Summary of a Flexible block counts sessions, not dates. "Today" is Tue Dec 22.
@MainActor
final class FlexibleSummaryTests: FlexibleOrderTestCase {
    func test_theHeader_isDoneOutOfTheBlocksTotal() throws {
        for (style, text) in [(ScheduleStyle.flexible, "Week 2 of 4 · 1/4 sessions"), (.fixed, "Week 4 of 4 · 1/3 sessions")] {
            let b = try make(style)
            b.meso.totalWeeks = 4
            _ = try added(b, day: 30)
            b.meso.sessions.first { $0.programIndex == nil }?.date = at(12, 30, 12)
            try b.ctx.save()
            let h = MesoHeader.of(b.meso, now: now)
            if style == .flexible { XCTAssertEqual("\(h.weekText) · \(h.sessionsText)", text) }
            else { XCTAssertNotEqual("\(h.sessionsText)", "1/4 sessions", "Fixed days still counts what is due") }
        }
    }

    func test_whatIsLeft_isACount_andAPastDateDoesNotMakeItTheFinalWeek() throws {
        let b = try make(.flexible)
        for s in [b.first, b.second, b.next] { s.date = at(12, 1, 12) }
        try b.ctx.save()
        let r = MesoRemaining.of(b.meso, now: now)
        XCTAssertEqual(r.remainingSessions, 3); XCTAssertEqual(r.weeksRemaining, 3); XCTAssertFalse(r.isFinalWeekOrOver)
        XCTAssertNil(r.lastPlannedDate)
        XCTAssertEqual(r.defaultStart, at(12, 23))
        XCTAssertEqual(r.cardHeadline(week: 2, totalWeeks: 4, finalWeekGuidance: "x"),
                       "Week 2 of 4 · 3 sessions left. Pick the next block when this one is nearly done.")
    }
}

/// Adherence against the previous block, for a Flexible block: nothing is due by a date. "Today" is Tue Dec 22.
@MainActor
final class FlexibleAdherenceTests: FlexibleOrderTestCase {
    func test_adherenceAgainstThePreviousBlock_isDoneOutOfTheBlocksSessions() throws {
        for (style, planned) in [(ScheduleStyle.flexible, 4), (.fixed, 3)] {
            let b = try make(style)
            let previous = block(b.ctx, start: at(11, 2))
            previous.status = .archived
            let s = session(b.ctx, previous, at(11, 2, 12), item(100), status: .completed)
            done(s.items[0], reps: 8, load: 100); s.completedAt = s.date; s.programIndex = 1
            _ = try added(b, day: 30)
            b.meso.sessions.first { $0.programIndex == nil }?.date = at(12, 15, 12)
            try b.ctx.save()
            let engine = AnalyticsEngine(sessions: try b.ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil)
            let c = try XCTUnwrap(engine.mesoComparison(blocks: [previous, b.meso], customs: [], profile: nil, asOf: now,
                                                        currentKey: b.meso.id?.uuidString ?? "\(b.meso.persistentModelID)"))
            XCTAssertEqual(c.adherenceCurrent.completed, 1)
            // Flexible: the block's four own sessions. Fixed days: the three dated by now, the added one among them.
            XCTAssertEqual(c.adherenceCurrent.planned, planned, "\(style)")
        }
    }
}

/// Adherence and weekly sets for a Flexible block: nothing is due by a date. "Today" is Tue Dec 22.
@MainActor
final class FlexibleAnalyticsTests: FlexibleOrderTestCase {
    private func snapshot(_ b: Block) throws -> AnalyticsSnapshot {
        AnalyticsEngine(sessions: try b.ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil).snapshot
    }
}

/// Weekly sets per muscle for a Flexible block: a session still to do is due in no week. "Today" is Tue Dec 22.
@MainActor
final class FlexibleWeeklySetsTests: FlexibleOrderTestCase {
    /// The week of Dec 7 (the done session), with two more sessions dated in it: one still to do, one skipped.
    private func week(_ style: ScheduleStyle) throws -> MuscleWeek {
        let b = try make(style)
        b.first.date = at(12, 8, 12); b.first.plannedDate = b.first.date
        b.second.date = at(12, 9, 12); b.second.plannedDate = b.second.date; b.second.skippedAt = at(12, 9, 12)
        try b.ctx.save()
        let snap = AnalyticsEngine(sessions: try b.ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil).snapshot
        return try XCTUnwrap(MuscleVolume.weekly(in: snap, asOf: now).first)
    }

    func test_aSessionStillToDo_countsInNoWeek_aSkippedOneDoes() throws {
        let flexible = try week(.flexible), fixed = try week(.fixed)
        XCTAssertEqual([flexible.completedSessions, flexible.plannedSessions], [1, 2])
        XCTAssertEqual([fixed.completedSessions, fixed.plannedSessions], [1, 3])
        XCTAssertTrue(flexible.isFlexible); XCTAssertFalse(fixed.isFlexible)
        XCTAssertEqual(flexible.sessionsText, "1"); XCTAssertEqual(fixed.sessionsText, "1/3")
    }

    func test_aSessionDone_countsInTheWeekItWasDone() throws {
        let b = try make(.flexible)
        done(b.first.items[0], reps: 8, load: 100)
        b.first.status = .completed; b.first.date = at(12, 9, 12); b.first.completedAt = b.first.date; b.first.plannedDate = at(12, 16, 12)
        try b.ctx.save()
        let snap = AnalyticsEngine(sessions: try b.ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil).snapshot
        XCTAssertEqual(MuscleVolume.weekly(in: snap, asOf: now).first?.completedSessions, 2)
    }
}

/// The Program tab and Today, for a Flexible block: a count done out of the total, and dates named as the earliest.
@MainActor
final class FlexibleProgramAndTodayReadsTests: FlexibleOrderTestCase {
    func test_theProgramTab_countsDoneOutOfTheTotal() throws {
        for (style, text) in [(ScheduleStyle.flexible, "1 of 4 sessions done"), (.fixed, "3 upcoming sessions")] {
            XCTAssertEqual(ProgramListSessions.countText(try make(style).meso, upcoming: 3), text)
        }
    }

    func test_todaysDates_areTheEarliest_onlyInAFlexibleBlock() throws {
        for (style, flexible) in [(ScheduleStyle.flexible, true), (.fixed, false)] {
            let b = try make(style)
            XCTAssertEqual(TodaySessions.earliestText(b.next), flexible ? "Earliest December 28, 2026" : nil)
            XCTAssertNil(TodaySessions.earliestText(b.done))
            XCTAssertEqual(TodaySessions.nextLine(b.next).contains("earliest "), flexible)
        }
    }
}

/// The schedule style on the rest days screen. "Today" is Tue Dec 22; Dec 14 and 21 are past-dated and unstarted.
@MainActor
final class ScheduleStyleSwitchTests: FlexibleOrderTestCase {
    private func world(_ style: ScheduleStyle, pattern: Bool = true) throws -> Block {
        let b = try make(style)
        b.meso.dayGaps = pattern ? [2] : nil
        try b.ctx.save()
        return b
    }
    private func plan(_ b: Block, _ style: ScheduleStyle) -> BlockReschedule.Plan {
        BlockReschedule.planRestore(b.meso, style: style, context: b.ctx, now: now)
    }
    private func dates(_ b: Block) -> [Int] { [b.first, b.second, b.next].map { cal.component(.day, from: $0.date) } }

    func test_becomingFlexible_previewsEveryUnstartedSession_andWritesOnlyOnApply() throws {
        let b = try world(.fixed)
        let p = plan(b, .flexible)
        XCTAssertEqual(p.style, .flexible)
        XCTAssertEqual(p.moves.count, 3)
        XCTAssertEqual(b.meso.style, .fixed); XCTAssertEqual(dates(b), [14, 21, 28], "the preview writes nothing")
        XCTAssertTrue(RestoreRestDaysText.summary(p).contains("This block becomes Flexible"))
        XCTAssertTrue(RestoreRestDaysText.confirmTitle(p).hasPrefix("Back up, switch to Flexible and move"), RestoreRestDaysText.confirmTitle(p))
        try BlockReschedule.apply(p, in: b.ctx)
        XCTAssertEqual(b.meso.scheduleStyle, "flexible")
        XCTAssertEqual(dates(b).first, 22)
        XCTAssertEqual(cal.component(.day, from: b.done.date), 7)
    }

    func test_becomingFlexible_laysAPastSessionALaterOneOvertook() throws {
        let b = try world(.fixed)
        try finish(b.second, on: 21, in: b.ctx)          // the later Upper A was done: Fixed days lets the Dec 14 one go
        XCTAssertEqual(SessionItemEditService.overdueSessions(in: b.meso.sessions, now: now).count, 0)
        XCTAssertTrue(plan(b, .flexible).moves.contains { $0.session === b.first })
        XCTAssertFalse(BlockReschedule.planRestore(b.meso, context: b.ctx, now: now).moves.contains { $0.session === b.first })
    }

    func test_goingBack_movesNothing() throws {
        let b = try world(.flexible)
        let p = plan(b, .fixed)
        XCTAssertNil(p.refusal); XCTAssertTrue(p.isApplicable); XCTAssertTrue(p.moves.isEmpty)
        XCTAssertEqual(RestoreRestDaysText.confirmTitle(p), "Back up and switch to Fixed days")
        XCTAssertEqual(RestoreRestDaysText.summary(p).last, "This block goes back to Fixed days. Nothing moves; a session dated in the past shows as missed")
        try BlockReschedule.apply(p, in: b.ctx)
        XCTAssertNil(b.meso.scheduleStyle); XCTAssertEqual(dates(b), [14, 21, 28])
    }

    func test_goingBack_withABlockWaiting_saysWhatItsDateWillDo() throws {
        let b = try world(.flexible)
        let draft = MesoBlock(name: "Next", startDate: at(12, 18), status: .draft); b.ctx.insert(draft)
        session(b.ctx, draft, at(12, 18, 12), item(100))
        try b.ctx.save()
        XCTAssertTrue(RestoreRestDaysText.summary(plan(b, .fixed)).last?.hasPrefix("Your next block starts") == true)
    }

    func test_theStyleCanBeSaved_onABlockWithNoPattern() throws {
        let b = try world(.fixed, pattern: false)
        XCTAssertEqual(BlockReschedule.planRestore(b.meso, context: b.ctx, now: now).refusal, .noPattern, "no switch, still refused")
        let p = plan(b, .flexible)
        XCTAssertNil(p.refusal); XCTAssertTrue(p.isApplicable)
        try BlockReschedule.apply(p, in: b.ctx)
        XCTAssertEqual(b.meso.style, .flexible); XCTAssertEqual(dates(b), [14, 21, 28])
    }

    func test_aFailedSave_leavesTheStyle() throws {
        let b = try world(.fixed)
        XCTAssertThrowsError(try BlockReschedule.apply(plan(b, .flexible), in: b.ctx, hooks: .init(forceSaveFailure: true)))
        XCTAssertEqual(b.meso.scheduleStyle, "fixed", "as it was"); XCTAssertEqual(dates(b), [14, 21, 28])
    }

    /// The real screen: the two styles with their lines, and nothing to confirm until one is changed.
    func test_theRealScreen_offersBothStyles() async throws {
        let b = try world(.fixed)
        let host = BlockRescheduleTestCase()
        let window = try host.show(RestoreRestDaysFlow(meso: b.meso, onFinish: {}).modelContext(b.ctx))
        addTeardownBlock { window.isHidden = true; window.rootViewController = nil }
        try await host.until("the picker") { host.element("Flexible: sessions are done in program order", in: window) != nil }
        XCTAssertNotNil(host.element("Fixed days: each session has its own date", in: window))
        XCTAssertNotNil(host.element("Flexible", in: window))
        XCTAssertNil(b.meso.scheduleStyle.flatMap { $0 == "flexible" ? $0 : nil })
    }

    func test_theScreensName_coversBothJobs() {
        XCTAssertEqual(RestoreRestDaysText.title, "Schedule and rest days")
    }

    func test_theScreen_saysWhatEachStyleDoes() {
        let lines = RestoreRestDaysText.styleNotes.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("Fixed days:")); XCTAssertTrue(lines[1].hasPrefix("Flexible:"))
    }
}

@MainActor
final class TodayWaitingLineScreenTests: BlockRescheduleTestCase {
    func test_theRealTodayScreen_showsTheLine() async throws {
        let ctx = try context()
        let current = block(ctx, start: at(12, 7)); current.scheduleStyle = ScheduleStyle.flexible.rawValue
        session(ctx, current, at(12, 14, 12), week: 1, item(100)).programIndex = 1
        let draft = MesoBlock(name: "Next", startDate: at(12, 18), status: .draft)
        ctx.insert(draft)
        session(ctx, draft, at(12, 18, 12), week: 1, item(100)).programIndex = 1
        try ctx.save()
        let window = try show(TodayTabView().modelContainer(keep.last!))
        defer { window.isHidden = true }
        try await until("the line") { self.element("Next is waiting: 1 session left in your current block.", in: window) != nil }
    }
}

/// A screen that stays up while a load deletes sessions it listed.
@MainActor
final class DeletedSessionScreenTests: BlockRescheduleTestCase {
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    private func world() throws -> (ModelContext, MesoBlock) {
        _ = try context()
        let ctx = keep.last!.mainContext
        let b = block(ctx, start: at(12, 7)); b.scheduleStyle = ScheduleStyle.flexible.rawValue
        for (n, day) in [14, 21, 28].enumerated() { session(ctx, b, at(12, day, 12), week: n + 1, item(100)).programIndex = n + 1 }
        try ctx.save()
        return (ctx, b)
    }

    /// Shows `screen`, loads maintenance underneath it and lets it redraw. A screen that reads a deleted session stops the app.
    private func loadUnder<V: View>(_ screen: (ModelContext, MesoBlock) -> V) async throws {
        let (ctx, b) = try world()
        let window = try show(screen(ctx, b).modelContainer(keep.last!))
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 700_000_000)
        try MaintenanceProgramSeeder.seed(from: b, trainingWeekdays: [2, 6], totalWeeks: 1, startDate: at(12, 25), context: ctx)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<Session>()).filter { $0.meso === b }.count, 0, "the load deleted them")
    }

    func test_today_survivesTheLoad() async throws { try await loadUnder { _, _ in TodayTabView() } }
    func test_program_survivesTheLoad() async throws { try await loadUnder { _, _ in NavigationStack { ProgramPlanView() } } }
    func test_analytics_survivesTheLoad() async throws { try await loadUnder { _, _ in AnalyticsView() } }
    func test_history_survivesTheLoad() async throws { try await loadUnder { _, _ in HistoryView() } }
    func test_mesoSummary_survivesTheLoad() async throws { try await loadUnder { _, b in MesoSummaryView(meso: b, onNextBlock: { _ in }) } }
    func test_anOpenSessionScreen_survivesTheLoad() async throws {
        try await loadUnder { _, b in NavigationStack { SessionView(session: ProgramOrder.listed(b.sessions)[0]) } }
    }
    func test_anOpenDayEditor_survivesTheLoad() async throws {
        try await loadUnder { _, b in NavigationStack { ProgramDayDetailView(session: ProgramOrder.listed(b.sessions)[0]) } }
    }

    /// A session screen left open on one tab while the load runs from another, then returned to.
    private func comeBack<V: View>(to screen: @escaping (Session) -> V) async throws {
        let (ctx, b) = try world()
        let tabs = TabSwitch()
        let open = ProgramOrder.listed(b.sessions)[0]
        let window = try show(TwoTabs(tabs: tabs, first: NavigationStack { screen(open) }).modelContainer(keep.last!))
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 700_000_000)
        tabs.selection = 1
        try await Task.sleep(nanoseconds: 700_000_000)
        try MaintenanceProgramSeeder.seed(from: b, trainingWeekdays: [2, 6], totalWeeks: 1, startDate: at(12, 25), context: ctx)
        tabs.selection = 0
        try await Task.sleep(nanoseconds: 1_500_000_000)
    }

    func test_returningToAnOpenSessionScreen_afterTheLoad_doesNotReadIt() async throws { try await comeBack { SessionView(session: $0) } }
    func test_returningToAnOpenDayEditor_afterTheLoad_doesNotReadIt() async throws { try await comeBack { ProgramDayDetailView(session: $0) } }
}

private final class TabSwitch: ObservableObject { @Published var selection = 0 }

private struct TwoTabs<First: View>: View {
    @ObservedObject var tabs: TabSwitch
    let first: First
    var body: some View {
        TabView(selection: $tabs.selection) {
            first.tabItem { Text("One") }.tag(0)
            Text("Other").tabItem { Text("Two") }.tag(1)
        }
    }
}

/// The Program tab's header card: its "Sets per muscle" row is its own List row, so a tap on it is its own.
@MainActor
final class SetsPerMuscleRowTests: BlockRescheduleTestCase {
    func test_setsPerMuscle_hasItsOwnRow_apartFromChangeProgram() async throws {
        let ctx = try context()
        let current = block(ctx, start: at(12, 7))
        session(ctx, current, at(12, 28, 12), week: 1, item(100)).programIndex = 1
        try ctx.save()
        let window = try show(NavigationStack { ProgramPlanView(onViewMesoSummary: {}, onChangeProgram: {}) }.modelContainer(keep.last!))
        defer { window.isHidden = true }
        try await until("the rows") { self.element("Sets per muscle", in: window) != nil && self.element(ChangeProgramRow.subtitle, in: window) != nil }
        try await Task.sleep(nanoseconds: 700_000_000)
        func lists(_ v: UIView) -> [UICollectionView] { (v as? UICollectionView).map { [$0] } ?? v.subviews.flatMap(lists) }
        let list = try XCTUnwrap(lists(window).first)
        func row(_ text: String) throws -> IndexPath {
            let frame = try XCTUnwrap(element(text, in: window), text).accessibilityFrame
            let point = list.convert(CGPoint(x: frame.midX, y: frame.midY), from: window)
            return try XCTUnwrap(list.indexPathForItem(at: point), "the row of \(text)")
        }
        XCTAssertNotEqual(try row("Sets per muscle"), try row(ChangeProgramRow.subtitle), "one row per destination")
    }
}

// MARK: - Fixed maintenance keeps every program day

@MainActor
final class MaintenanceDaysTests: XCTestCase {
    private var keep: [ModelContainer] = []

    /// Mark's block on Dec 25 has trained two of its six days. Maintenance started Dec 27 still has all six.
    func test_markDec25_maintenanceFromDec27_hasAllSixDays() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1225"] else { throw XCTSkip("set TEST_RUNNER_EP_MARK_1225") }
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        let meso = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        XCTAssertEqual(meso.style, .fixed)
        let start = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 9)))
        try MaintenanceProgramSeeder.seed(from: meso, trainingWeekdays: [1, 2, 3, 4, 6, 7], totalWeeks: 4, startDate: start, context: ctx)
        let block = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        XCTAssertTrue(block.isMaintenance)
        let sessions = block.sessions.sorted { $0.date < $1.date }
        XCTAssertEqual(Set(sessions.compactMap(\.dayLabel)), ["Push A", "Legs A", "Pull A", "Push B", "Legs B", "Pull B"])
        XCTAssertEqual(sessions.prefix(6).compactMap(\.dayLabel), ["Push A", "Legs A", "Pull A", "Push B", "Legs B", "Pull B"])
        XCTAssertEqual(sessions.count, 24)
        XCTAssertTrue(sessions.allSatisfy { !$0.items.isEmpty })
    }
}

/// Undo skip: what the skip moved on is recorded beside the store, and put back only where nothing has touched it since.
@MainActor
final class UndoSkipTests: SkipHandForwardTestCase {

    func test_skipRecordsWhatItHandedForward_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let (b, coach) = try written(style)
            let held = b.second.items[0].suggestedLoad
            try skip(b.first, b)
            let record = try XCTUnwrap(SessionItemEditService.skipRecord(of: b.first), "\(style)")
            XCTAssertEqual(record.items.map(\.before.suggestedLoad), [held], "\(style)")
            XCTAssertEqual(record.items.map(\.after.suggestedLoad), [coach], "\(style)")
        }
    }

    func test_theNothingLoggedSkip_recordsItToo() throws {
        let (b, coach) = try written()
        try SessionItemEditService.skipUnlogged(b.first, now: at(12, 14, 9), in: b.ctx)
        XCTAssertEqual(SessionItemEditService.skipRecord(of: b.first)?.items.map(\.after.suggestedLoad), [coach])
    }
}

@MainActor
final class UndoSkipPlanTests: SkipHandForwardTestCase {

    private func export(_ b: Block) throws -> NSDictionary { try BackupTestSupport.exportJSON(b.ctx) as NSDictionary }

    @discardableResult
    private func undo(_ s: Session, _ b: Block, day: Int = 8) throws -> Bool {
        try SessionItemEditService.undoSkip(s, context: b.ctx, now: at(12, day, 10))
    }

    private func plan(_ s: Session, _ b: Block, day: Int = 8) -> SessionItemEditService.UndoSkipPlan? {
        SessionItemEditService.planUndoSkip(s, context: b.ctx, now: at(12, day, 10))
    }

    func test_skipThenUndo_leavesTheExportAsItWas_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let (b, _) = try written(style)
            let before = try export(b)
            try skip(b.first, b)
            XCTAssertNotEqual(try export(b), before, "control")
            let p = try XCTUnwrap(plan(b.first, b))
            XCTAssertEqual(p.restores.map { $0 === b.second }, [true], "\(style)")
            XCTAssertTrue(p.keeps.isEmpty && p.onRecord && p.occupant == nil, "\(style)")
            XCTAssertTrue(try undo(b.first, b))
            XCTAssertEqual(try export(b), before, "\(style)")
            XCTAssertNil(SessionItemEditService.skipRecord(of: b.first))
        }
    }

    func test_aLaterSessionEditedOrStartedSince_keepsItsLoads_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            for edit in ["load", "planEdited", "logged"] {
                let (b, _) = try written(style)
                try skip(b.first, b)
                switch edit {
                case "load": b.second.items[0].suggestedLoad += 5
                case "planEdited": b.second.items[0].planEdited = true
                default: done(b.second.items[0], reps: 8)
                }
                try b.ctx.save()
                let held = b.second.items[0].suggestedLoad
                let p = try XCTUnwrap(plan(b.first, b))
                XCTAssertEqual(p.keeps.map { $0 === b.second }, [true], "\(style) \(edit)")
                XCTAssertTrue(p.restores.isEmpty, "\(style) \(edit)")
                XCTAssertTrue(try undo(b.first, b))
                XCTAssertNil(b.first.skippedAt)
                XCTAssertEqual(b.second.items[0].suggestedLoad, held, "\(style) \(edit)")
            }
        }
    }

    func test_itsDayTaken_itGoesToTheNextFreeDay_inBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let (b, _) = try written(style)
            let had = b.first.date
            try skip(b.first, b)
            b.second.date = had                                             // another session moved onto its day
            try b.ctx.save()
            let p = try XCTUnwrap(plan(b.first, b))
            XCTAssertTrue(p.occupant === b.second, "\(style)")
            XCTAssertEqual(p.date, cal.date(byAdding: .day, value: 1, to: had), "\(style)")
            XCTAssertTrue(try undo(b.first, b))
            XCTAssertEqual(b.first.date, p.date, "\(style)")
        }
    }

    /// A day long past that another session holds: not the day after it, which is past too, but the first free one from today.
    func test_aPastDayTaken_looksFromToday() throws {
        let (b, _) = try written()
        let had = b.first.date
        try skip(b.first, b)
        b.second.date = had
        try b.ctx.save()
        XCTAssertEqual(plan(b.first, b, day: 18)?.date, cal.date(byAdding: .day, value: 4, to: had), "Dec 18")
    }

    /// Fixed days: a day in the waiting block's time is not offered, and nothing changes.
    func test_fixed_aDayInTheNextBlocksTime_isRefused() throws {
        let (b, _) = try written()
        let had = b.first.date
        try skip(b.first, b)
        b.second.date = had
        let start = try XCTUnwrap(cal.date(byAdding: .day, value: 1, to: had))
        let next = MesoBlock(name: "Next", startDate: start, status: .draft, totalWeeks: 4)
        b.ctx.insert(next)
        session(b.ctx, next, start, item())                       // a block with no sessions is not waiting
        try b.ctx.save()
        let p = try XCTUnwrap(plan(b.first, b))
        XCTAssertNotNil(p.blockedByNextStart)
        XCTAssertEqual(UndoSkipText.title(p), "Can't undo this skip")
        XCTAssertFalse(try undo(b.first, b))
        XCTAssertNotNil(b.first.skippedAt)
        XCTAssertEqual(b.first.date, had)
    }

    func test_aSkipMarkItClearedStaysCleared_andAPainMarkStays() throws {
        let (b, _) = try written()
        done(b.first.items[0], reps: nil)
        b.first.items[0].setFeedbackBySet = [SetFeedback.pain.rawValue, "", ""]
        try b.ctx.save()
        try SessionItemEditService.skipUnlogged(b.first, now: at(12, 14, 9), in: b.ctx)
        let marks = b.first.items[0].restPausePatternsBySet
        XCTAssertEqual(marks, ["SKIP", "", ""], "control")
        XCTAssertTrue(try undo(b.first, b, day: 14))
        XCTAssertEqual(b.first.items[0].restPausePatternsBySet, marks)
        XCTAssertEqual(b.first.status, .planned)
    }

    func test_aSkipWithNoRecord_isUndone_andLaterSessionsStay() throws {
        let (b, coach) = try written()
        b.first.skippedAt = at(12, 8, 9)
        b.second.items[0].suggestedLoad = coach
        try b.ctx.save()
        let p = try XCTUnwrap(plan(b.first, b))
        XCTAssertFalse(p.onRecord)
        XCTAssertTrue(try undo(b.first, b))
        XCTAssertNil(b.first.skippedAt)
        XCTAssertEqual(b.second.items[0].suggestedLoad, coach)
    }

    func test_theSkippedList_isTheCurrentBlocks_inProgramOrder() throws {
        let (b, _) = try written()
        XCTAssertTrue(ProgramListSessions.skipped([b.next, b.second, b.first, b.done]).isEmpty)
        b.next.skippedAt = now; b.first.skippedAt = now; b.done.skippedAt = now
        XCTAssertEqual(ProgramListSessions.skipped([b.next, b.second, b.first, b.done]).map(\.date), [b.first.date, b.next.date])
    }

    /// One row, above everything else on the Program tab, closed until tapped, and not there with nothing skipped.
    func test_theSkippedRow_isFirst_collapsed_andOnlyWithSkips() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Features/Home/ProgramPlanView.swift"), encoding: .utf8)
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(words.contains("List { if !skippedSessions.isEmpty { skippedSection } ScheduledBlockSection()"), "first, only with skips")
        XCTAssertTrue(words.contains("DisclosureGroup(ProgramListSessions.skippedTitle(skippedSessions.count), isExpanded: $showSkipped)"))
        XCTAssertTrue(words.contains("@State private var showSkipped = false"), "closed to begin with")
        XCTAssertEqual(ProgramListSessions.skippedTitle(2), "Skipped (2)")
    }

    func test_theQuestion_saysWhereItGoes_andWhatHappensToTheLoads() throws {
        func day(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }
        for style in ScheduleStyle.allCases {
            let (b, _) = try written(style)
            try skip(b.first, b)
            let name = try XCTUnwrap(b.first.dayLabel)
            let moved = "The loads the skip moved to \(name) (\(day(b.second.date))) go back."
            let flex = style == .flexible ? " It is next in line." : ""
            XCTAssertEqual(UndoSkipText.message(try XCTUnwrap(plan(b.first, b)), now: at(12, 8, 10)),
                           "\(name) goes back to \(day(b.first.date)).\(flex) \(moved)", "\(style)")
            b.second.items[0].planEdited = true
            XCTAssertTrue(UndoSkipText.message(try XCTUnwrap(plan(b.first, b)), now: at(12, 8, 10))
                .hasSuffix("has been started or changed since, so it keeps its loads."), "\(style)")
        }
    }

    func test_onlyASkippedUnfinishedSessionOfTheCurrentBlock() throws {
        let (b, _) = try written()
        XCTAssertNil(plan(b.first, b), "not skipped")
        b.done.skippedAt = now
        XCTAssertNil(plan(b.done, b), "finished")
        try skip(b.first, b)
        b.first.meso?.status = .archived
        XCTAssertNil(plan(b.first, b), "block over")
    }
}

/// The skip record: what happens when it cannot be written, when it goes, and what it is named by and holds.
@MainActor
final class SkipRecordLifeTests: SkipHandForwardTestCase {

    private var dir: URL { SessionItemEditService.skipRecordDirectory() }
    private func file(_ s: Session) throws -> URL { dir.appendingPathComponent("skip-\(try XCTUnwrap(s.id).uuidString).json") }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func test_aRecordThatCannotBeWritten_leavesTheSkip_andUndoTakesTheNoRecordPath() throws {
        let (b, coach) = try written()
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: blocked)                                   // a file where the directory should go
        defer { try? FileManager.default.removeItem(at: blocked) }
        try SessionItemEditService.skip(b.first, now: at(12, 8, 9), in: b.ctx, recordDirectory: blocked)
        XCTAssertEqual(b.first.skippedAt, at(12, 8, 9))
        XCTAssertFalse(b.ctx.hasChanges, "saved")
        XCTAssertEqual(loads(b.second), [coach])
        let p = try XCTUnwrap(SessionItemEditService.planUndoSkip(b.first, context: b.ctx, now: at(12, 8, 10), recordDirectory: blocked))
        XCTAssertFalse(p.onRecord)
        XCTAssertTrue(p.restores.isEmpty && p.keeps.isEmpty)
        XCTAssertTrue(UndoSkipText.message(p, now: at(12, 8, 10)).hasSuffix("isn't on record, so they stay as they are."))
        XCTAssertTrue(try SessionItemEditService.undoSkip(b.first, context: b.ctx, now: at(12, 8, 10), recordDirectory: blocked))
        XCTAssertNil(b.first.skippedAt)
        XCTAssertEqual(loads(b.second), [coach])
    }

    func test_theRecordGoes_whenTheSkipIsUndone() throws {
        let (b, _) = try written()
        try skip(b.first, b)
        let url = try file(b.first)
        XCTAssertTrue(exists(url))
        try SessionItemEditService.undoSkip(b.first, context: b.ctx, now: at(12, 8, 10))
        XCTAssertFalse(exists(url))
    }

    /// A waiting block discarded: the session and its record both go.
    func test_theRecordGoes_whenItsSessionIsDeleted() throws {
        let ctx = try context(), next = MesoBlock(name: "Next", startDate: at(12, 28), status: .draft, totalWeeks: 4)
        ctx.insert(next)
        let s = session(ctx, next, at(12, 28, 9), item())
        try ctx.save()
        try SessionItemEditService.skip(s, now: at(12, 26, 9), in: ctx)
        let url = try file(s)
        XCTAssertTrue(exists(url), "control")
        XCTAssertTrue(ScheduledBlockService.discard(next, context: ctx))
        XCTAssertFalse(exists(url))
    }

    /// A new program replaces the block: a skipped session before the start stays in the archived block, its record does not.
    func test_theRecordGoes_whenItsBlockEnds() throws {
        let (b, _) = try written()
        try skip(b.first, b)
        let url = try file(b.first)
        XCTAssertTrue(exists(url), "control")
        let start = at(12, 18)
        try DUPProgramReplaceService.replacePlannedProgram(startDate: start, trainingWeekdays: [1, 2, 3, 4, 6, 7], context: b.ctx, now: start)
        XCTAssertEqual(b.first.meso?.status, .archived, "control: the session is still there")
        XCTAssertNotNil(b.first.skippedAt)
        XCTAssertFalse(exists(url))
    }

    func test_launchRemovesARecordNothingCanUse_andKeepsALiveOne() throws {
        let (b, _) = try written()
        try skip(b.first, b)
        let live = try file(b.first), stray = dir.appendingPathComponent("skip-\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: stray)
        SessionItemEditService.pruneSkipRecords(in: b.ctx)
        XCTAssertTrue(exists(live))
        XCTAssertFalse(exists(stray))
    }

    /// Every file that deletes a session or ends a block clears the records after its save; a new one has to be listed here.
    func test_everyPlaceThatDeletesOrEnds_clearsTheRecords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (path, calls) in [("Domain/Logic/SessionItemEditService.swift", 1), ("Domain/Logic/SessionItemEditService+NextMeso.swift", 1),
                              ("Domain/Programs/MaintenanceProgramSeeder.swift", 3), ("Domain/Programs/DUPProgramReplaceService.swift", 1),
                              ("Domain/Programs/ScheduledBlockService.swift", 2), ("Features/Home/ProgramPlanView.swift", 1),
                              ("Domain/Backup/BackupSnapshotImporter.swift", 1), ("App/ElitePerformanceApp.swift", 1)] {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            let found = text.components(separatedBy: "\n").filter { $0.contains("pruneSkipRecords(in:") && !$0.contains("static func") }
            XCTAssertEqual(found.count, calls, path)
        }
    }

    /// Named by the session's id; inside, ids, numbers and the plan notes, with no exercise id or name; in the app's own container, not the
    /// app group.
    func test_theRecord_isNamedByTheSessionId_holdsNoExercise_andStaysInTheAppsContainer() throws {
        let (b, _) = try written()
        b.second.items[0].exerciseNameSnapshot = "Barbell Bench Press"
        try b.ctx.save()
        try skip(b.first, b)
        let url = try file(b.first)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("Barbell Bench Press"))
        XCTAssertFalse(text.contains(b.second.items[0].exerciseId))
        XCTAssertEqual(url.lastPathComponent, "skip-\(try XCTUnwrap(b.first.id).uuidString).json")
        XCTAssertTrue(url.path.hasPrefix(NSHomeDirectory()))
        XCTAssertFalse(url.path.contains("AppGroup"))
    }
}

/// On a Flexible block every route that moves an unstarted session lays every unstarted session out again, by the stored pattern and the
/// conflict test. None shifts a part of the schedule.
@MainActor
final class FlexibleWholeLayoutTests: FlexibleRulesTestCase {

    private func dates(_ s: [Session]) -> [String] { s.map { d($0.date) } }

    /// Rest today on the first day. The old slide stopped at the pattern's rest day and left Lower C the day before Lower A.
    func test_restToday_laysEveryLaterSessionOutAgain_fixedDaysAsBefore() throws {
        for (style, expected) in [(ScheduleStyle.flexible, ["12/8", "12/9", "12/10", "12/11", "12/12", "12/14", "12/15", "12/16", "12/17", "12/18"]),
                                  (.fixed, ["12/8", "12/9", "12/10", "12/11", "12/12", "12/13", "12/14", "12/15", "12/16", "12/17"])] {
            let r = try rules(style)
            let plan = SessionItemEditService.planRestToday(meso: r.meso, context: r.ctx, now: at(12, 7, 9))
            XCTAssertEqual(plan.moves.count, style == .flexible ? 10 : 5, "\(style): the preview lists what will move")
            try SessionItemEditService.applySlide(plan, in: r.ctx)
            XCTAssertEqual(dates(r.s), expected, "\(style)")
        }
    }

    func test_restToday_saysWhatItDoes_inEachStyle() throws {
        for (style, footer) in [(ScheduleStyle.flexible, RestTodayModel.flexibleFooter), (.fixed, RestTodayModel.footer)] {
            let r = try rules(style)
            XCTAssertEqual(RestTodayModel.footer(for: SessionItemEditService.planRestToday(meso: r.meso, context: r.ctx, now: at(12, 7, 9))), footer)
        }
    }

    /// The pattern cycles every six days, so a plain seven-day shift leaves two rest days where it has one.
    func test_insertingAndRemovingADeload_keepsThePatternsRest() throws {
        let r = try rules()
        pin(at(12, 7, 9))
        let original = dates(r.s)
        try SessionItemEditService.insertDeloadWeek(
            SessionItemEditService.planInsertDeloadWeek(meso: r.meso, context: r.ctx, now: at(12, 7, 9), week: 2), in: r.ctx)
        let deload = r.meso.sessions.filter { $0.insertedDeload == true }.sorted { $0.date < $1.date }
        XCTAssertEqual(dates(deload), ["12/13", "12/14", "12/15", "12/16", "12/17"])
        XCTAssertEqual(dates(Array(r.s[5...])), ["12/19", "12/20", "12/21", "12/22", "12/23"])
        try SessionItemEditService.removeInsertedDeloadWeek(
            SessionItemEditService.planRemoveInsertedDeloadWeek(meso: r.meso, context: r.ctx, now: at(12, 7, 9)), in: r.ctx)
        XCTAssertEqual(dates(r.s), original)
    }

    /// Upper A skipped, Lower B trained on its day, then the skip undone: Upper A is next again and the rest follow it.
    func test_undoingASkip_laysEveryUnstartedSessionOutAgain() throws {
        let r = try rules()
        let records = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: records) }
        try train(r.s[0], on: 7, r.ctx)
        try SessionItemEditService.skip(r.s[1], now: at(12, 8, 8), in: r.ctx, recordDirectory: records)
        BlockReschedule.followFirstSet(of: r.s[2], context: r.ctx, now: at(12, 8, 9))
        try train(r.s[2], on: 8, r.ctx)
        XCTAssertTrue(try SessionItemEditService.undoSkip(r.s[1], context: r.ctx, now: at(12, 8, 20), recordDirectory: records))
        // Upper A and Upper B are neighbours once Lower B is done, so the conflict test puts a day between them (12/10 is left empty).
        XCTAssertEqual(dates([r.s[1]] + Array(r.s[3...])), ["12/9", "12/11", "12/12", "12/14", "12/15", "12/16", "12/17", "12/18"])
    }

    /// The reported case: Angela's Dec 27 18:48 backup, Rest today on Dec 28. TEST_RUNNER_EP_ANGELA_1227.
    func test_angelasRestDay_leavesNoTwoLowersTogether() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_ANGELA_1227"] else { throw XCTSkip("set TEST_RUNNER_EP_ANGELA_1227") }
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore() }
        let c = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12))!
        pin(now)
        let meso = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        XCTAssertEqual(meso.style, .flexible)
        XCTAssertEqual(meso.dayGaps, [1, 1, 1, 1, 2])
        try SessionItemEditService.applySlide(SessionItemEditService.planRestToday(meso: meso, context: ctx, now: now), in: ctx)
        let ahead = BlockReschedule.program(of: meso).filter(BlockReschedule.isUnstarted)
        XCTAssertEqual(ahead.prefix(8).map { d($0.date) }, ["12/29", "12/30", "12/31", "1/1", "1/2", "1/4", "1/5", "1/6"])
        let halves = RestPatternSuggestion.days(context: ctx)
        for (a, b) in zip(ahead, ahead.dropFirst()) where Calendar.current.dateComponents([.day], from: a.date, to: b.date).day == 1 && b.dayLabel == "Lower A" {
            XCTFail("\(a.dayLabel ?? "?") \(d(a.date)) then \(b.dayLabel ?? "?") \(d(b.date)), conflict \(halves(b).conflicts(with: halves(a), keepingHalvesApart: true))")
        }
    }
}

/// What a preview shows is what applying it writes, on a Flexible block, for every route that moves unstarted sessions.
@MainActor
final class FlexiblePreviewTests: FlexibleRulesTestCase {

    private typealias Service = SessionItemEditService

    private func rows(_ sessions: [Session]) -> [String] { sessions.map { "\($0.weekIndex) \($0.dayLabel ?? "?") \(d($0.date))" }.sorted() }

    /// `meso`'s sessions as the preview says they will be: each moved one on its new day, the rest where they are.
    private func previewed(_ meso: MesoBlock, moves: [Service.ShiftedSession], without gone: [Session] = [],
                           adding: [Service.DeloadSessionPlan] = [], week: Int = 0) -> [String] {
        let kept = meso.sessions.filter { s in !gone.contains { $0 === s } }
        let list = kept.map { s -> String in
            let m = moves.first { $0.session === s }
            return "\(m?.newWeek ?? s.weekIndex) \(s.dayLabel ?? "?") \(d(m?.newDate ?? s.date))"
        }
        return (list + adding.map { "\(week) \($0.dayLabel ?? "?") \(d($0.date))" }).sorted()
    }

    func test_restToday_previewIsWhatApplies() throws {
        let r = try rules()
        let plan = Service.planRestToday(meso: r.meso, context: r.ctx, now: at(12, 7, 9))
        let shown = previewed(r.meso, moves: plan.moves)
        try Service.applySlide(plan, in: r.ctx)
        XCTAssertEqual(rows(r.meso.sessions), shown)
    }

    func test_move_previewIsWhatApplies() throws {
        let r = try rules()
        let plan = Service.planPlaceOverdue(r.s[0], on: at(12, 10, 12), context: r.ctx, now: at(12, 9, 9))
        XCTAssertNil(plan.refusal)
        let shown = previewed(r.meso, moves: plan.moves)
        try Service.applySlide(plan, in: r.ctx)
        XCTAssertEqual(rows(r.meso.sessions), shown)
    }

    /// Two days in, week 1 not trained yet, so the sessions before the deload move too.
    func test_insertDeload_previewIsWhatApplies() throws {
        for now in [7, 9] {
            let r = try rules()
            pin(at(12, now, 9))
            let plan = Service.planInsertDeloadWeek(meso: r.meso, context: r.ctx, now: at(12, now, 9), week: 2)
            XCTAssertNil(plan.refusal)
            let shown = previewed(r.meso, moves: plan.shifted + plan.relaid, adding: plan.deloadSessions, week: 2)
            try Service.insertDeloadWeek(plan, in: r.ctx)
            XCTAssertEqual(rows(r.meso.sessions), shown, "12/\(now)")
            XCTAssertEqual(plan.blockEndAfter.map(d), r.meso.sessions.map(\.date).max().map(d), "12/\(now)")
        }
    }

    func test_removeDeload_previewIsWhatApplies() throws {
        for now in [7, 9] {
            let r = try rules()
            pin(at(12, 7, 9))
            try Service.insertDeloadWeek(Service.planInsertDeloadWeek(meso: r.meso, context: r.ctx, now: at(12, 7, 9), week: 2), in: r.ctx)
            let plan = Service.planRemoveInsertedDeloadWeek(meso: r.meso, context: r.ctx, now: at(12, now, 9))
            XCTAssertNil(plan.refusal)
            let shown = previewed(r.meso, moves: plan.shifted + plan.relaid, without: plan.removals)
            try Service.removeInsertedDeloadWeek(plan, in: r.ctx)
            XCTAssertEqual(rows(r.meso.sessions), shown, "12/\(now)")
            XCTAssertEqual(plan.blockEndAfter.map(d), r.meso.sessions.map(\.date).max().map(d), "12/\(now)")
        }
    }

    func test_undoSkip_previewIsWhatApplies() throws {
        let r = try rules()
        let records = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: records) }
        try train(r.s[0], on: 7, r.ctx)
        try Service.skip(r.s[1], now: at(12, 8, 8), in: r.ctx, recordDirectory: records)
        BlockReschedule.followFirstSet(of: r.s[2], context: r.ctx, now: at(12, 8, 9))
        try train(r.s[2], on: 8, r.ctx)
        let plan = try XCTUnwrap(Service.planUndoSkip(r.s[1], context: r.ctx, now: at(12, 8, 20), recordDirectory: records))
        let shown = previewed(r.meso, moves: plan.moves + [.init(session: r.s[1], oldDate: r.s[1].date, newDate: plan.date, oldWeek: 1, newWeek: 1)])
        XCTAssertTrue(try Service.undoSkip(r.s[1], context: r.ctx, now: at(12, 8, 20), recordDirectory: records))
        XCTAssertEqual(rows(r.meso.sessions), shown)
    }
}
