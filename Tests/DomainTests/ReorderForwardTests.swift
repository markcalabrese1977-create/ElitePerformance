import XCTest
import SwiftData
@testable import ElitePerformance

/// A reorder carried to the rest of the program day: order, and nothing else.
@MainActor
final class ReorderForwardTests: XCTestCase {

    private let bench = "bench_press", fly = "seated_cable_fly", rope = "cable_tricep_rope_pushdown", skull = "ez_bar_skull_crusher"
    private var keep: [ModelContainer] = []

    private func makeContext() throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return ModelContext(c)
    }

    private func block(_ ctx: ModelContext, style: ScheduleStyle = .fixed) -> MesoBlock {
        let m = MesoBlock(name: "Block", startDate: Date(), totalWeeks: 8)
        m.scheduleStyle = style.rawValue
        ctx.insert(m)
        return m
    }

    /// Items in the order given; each one's plan is recognisably its own.
    @discardableResult
    private func session(_ ctx: ModelContext, _ meso: MesoBlock, days: Int, _ lifts: [String], label: String = "Push A",
                         status: SessionStatus = .planned, wave: String = "a") -> Session {
        let items = lifts.enumerated().map { n, id in
            let load = Double(100 + 5 * n + days)
            let i = SessionItem(order: n + 1, exerciseId: id, targetReps: 8 + n, targetSets: 3, targetRIR: 2, suggestedLoad: load, waveRaw: wave)
            i.plannedLoadsBySet = [load, load, load]
            i.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
            return i
        }
        let s = Session(date: Calendar.current.date(byAdding: .day, value: days, to: Date())!, status: status, weekIndex: 1 + days / 7,
                        dayLabel: label, items: items)
        s.meso = meso; ctx.insert(s); meso.sessions.append(s)
        return s
    }

    private func lifts(_ s: Session) -> [String] { s.items.sorted { $0.order < $1.order }.map(\.exerciseId) }

    /// Everything about an item but its order.
    private func values(_ s: Session) -> [String] {
        s.items.map { "\($0.persistentModelID.hashValue)|\($0.exerciseId)|\($0.targetSets)|\($0.targetReps)|\($0.targetRIR)|\($0.suggestedLoad)|\($0.plannedLoadsBySet)|\($0.waveRaw ?? "")|\($0.planEdited)|\($0.updatedAt?.timeIntervalSince1970 ?? 0)" }.sorted()
    }

    func test_everyLaterSessionOfTheDay_takesTheOrder_acrossWaves_andNothingElseChanges() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let source = session(ctx, m, days: 1, [bench, rope, fly, skull])
        let later = [session(ctx, m, days: 8, [bench, fly, skull, rope], wave: "b"),
                     session(ctx, m, days: 15, [bench, fly, skull, rope]),
                     session(ctx, m, days: 22, [bench, fly, skull, rope], wave: "deload")]
        later[1].items.first { $0.exerciseId == fly }?.planEdited = true
        try ctx.save()
        let before = later.map(values)

        XCTAssertEqual(ProgramPlanPropagationService.applyOrderForward(from: source), 3)
        try ctx.save()

        for s in later { XCTAssertEqual(lifts(s), [bench, rope, fly, skull]) }
        XCTAssertEqual(later.map(values), before, "order only: sets, reps, RIR, loads, wave, edited flag and stamp stay")
    }

    func test_onlyLaterUnstartedSessionsOfThatDayInThatBlock() throws {
        let ctx = try makeContext(); let m = block(ctx), other = block(ctx)
        let old = [bench, fly, rope], new = [rope, bench, fly]
        let source = session(ctx, m, days: 7, new, status: .inProgress)
        let target = session(ctx, m, days: 14, old)
        let skipped = session(ctx, m, days: 21, old); skipped.skippedAt = Date()
        let logged = session(ctx, m, days: 28, old)
        logged.items.first?.actualReps = [8]; logged.items.first?.actualLoads = [100]
        let left = [session(ctx, m, days: 0, old), session(ctx, m, days: 35, old, status: .completed),
                    session(ctx, m, days: 36, old, status: .inProgress), session(ctx, m, days: 15, old, label: "Push B"),
                    session(ctx, other, days: 14, old), skipped, logged]
        try ctx.save()

        XCTAssertEqual(ProgramPlanPropagationService.orderTargets(from: source).map(\.persistentModelID), [target.persistentModelID])
        ProgramPlanPropagationService.applyOrderForward(from: source)

        XCTAssertEqual(lifts(target), new)
        for s in left { XCTAssertEqual(lifts(s), old) }
    }

    func test_aLiftListedTwice_pairsByPosition_aMissingOneIsSkipped_andAnExtraOneKeepsItsPlace() throws {
        let ctx = try makeContext(); let m = block(ctx)
        // The source: fly moved to the front, bench listed twice, a skull crusher the later session does not have.
        let source = session(ctx, m, days: 1, [fly, bench, skull, bench])
        // The later session has no skull crusher, and a rope pushdown of its own in second place.
        let later = session(ctx, m, days: 8, [bench, rope, bench, fly])
        try ctx.save()
        let first = later.items.first { $0.order == 1 }!.persistentModelID, second = later.items.first { $0.order == 3 }!.persistentModelID

        ProgramPlanPropagationService.applyOrderForward(from: source)

        XCTAssertEqual(lifts(later), [fly, rope, bench, bench])
        XCTAssertEqual(later.items.sorted { $0.order < $1.order }.filter { $0.exerciseId == bench }.map(\.persistentModelID), [first, second])
    }

    func test_aFlexibleBlock_countsLaterByProgramOrder_notByDate() throws {
        let ctx = try makeContext(); let m = block(ctx, style: .flexible)
        let old = [bench, fly], new = [fly, bench]
        let source = session(ctx, m, days: 8, new)
        let behind = session(ctx, m, days: 1, old)
        let movedEarlier = session(ctx, m, days: 15, old)
        movedEarlier.date = Date()          // done later in the program, dated before the source
        try ctx.save()

        ProgramPlanPropagationService.applyOrderForward(from: source)

        XCTAssertEqual(lifts(movedEarlier), new)
        XCTAssertEqual(lifts(behind), old)
    }

    func test_aSessionAlreadyInOrder_isNotCountedOrRenumbered() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let source = session(ctx, m, days: 1, [bench, fly])
        let same = session(ctx, m, days: 8, [bench, fly])
        same.items.first { $0.exerciseId == fly }?.order = 5
        XCTAssertEqual(ProgramPlanPropagationService.applyOrderForward(from: source), 0)
        XCTAssertEqual(same.items.map(\.order).sorted(), [1, 5])
    }
}
