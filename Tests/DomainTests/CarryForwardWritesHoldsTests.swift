import XCTest
import SwiftData
@testable import ElitePerformance

/// Carry-forward writes the source's recommendation — bump, HOLD or REDUCE — into an unedited,
/// already-planned, same-letter target. Before this, only a bump over the stored load was
/// written, so a stale higher seed (hack squat 300 x 12,12,10 -> "hold 300" vs a 317.5 target)
/// survived every hold and reduction. Edited plans, exempt exercises, suppressing override
/// reasons, deload / bodyweight targets, the end of a chain and incomplete evidence still never
/// write.
final class CarryForwardWritesHoldsTests: XCTestCase {

    private let ex = "leg_extension"

    // MARK: - Fixture

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self,
                             UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return ModelContext(try ModelContainer(for: schema, configurations: config))
    }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    /// A logged source item. `loads` defaults to `load` on every logged set.
    private func source(
        _ id: String? = nil, wave: String? = "b", load: Double = 300, reps: [Int], loads: [Double]? = nil,
        rir: Int = 2, targetSets: Int? = nil, override: LoadOverrideReason? = nil
    ) -> SessionItem {
        let i = SessionItem(
            order: 1, exerciseId: id ?? ex, targetReps: 12, targetSets: targetSets ?? reps.count,
            targetRIR: 2, suggestedLoad: load, waveRaw: wave, repMin: 10, repMax: 12,
            loadOverrideReasonRaw: override?.rawValue
        )
        i.actualReps = reps
        i.actualLoads = loads ?? Array(repeating: load, count: reps.count)
        i.actualRIRs = Array(repeating: rir, count: reps.count)
        i.plannedLoadsBySet = Array(repeating: load, count: reps.count)
        i.setFeedbackBySet = Array(repeating: "", count: reps.count)
        return i
    }

    /// A planned, unlogged target carrying a seed load.
    private func target(
        _ id: String? = nil, wave: String? = "b", seed: Double = 317.5, sets: Int = 3, edited: Bool = false
    ) -> SessionItem {
        let i = SessionItem(
            order: 1, exerciseId: id ?? ex, targetReps: 12, targetSets: sets, targetRIR: 2,
            suggestedLoad: seed, waveRaw: wave, repMin: 10, repMax: 12
        )
        i.plannedLoadsBySet = Array(repeating: seed, count: sets)
        i.planEdited = edited
        return i
    }

    /// source in `day(-1)`, one target in `day(1)`. Returns the sessions' items for assertions.
    @discardableResult
    /// A context whose profile lists `exerciseId` as fixed-load (nothing is exempt by default).
    private func fixedLoadContext(_ exerciseId: String) throws -> ModelContext {
        let context = try makeContext()
        let profile = UserProfile()
        profile.setProgressionExempt(true, exerciseId: exerciseId)
        context.insert(profile)
        return context
    }

    private func run(
        _ src: SessionItem, _ tgt: SessionItem, context: ModelContext? = nil
    ) throws -> (ctx: ModelContext, srcSession: Session, tgtSession: Session) {
        let context = try context ?? makeContext()
        let srcSession = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
        let tgtSession = Session(date: day(20), status: .planned, weekIndex: 5, dayLabel: "Legs A", items: [tgt])
        context.insert(srcSession); context.insert(tgtSession)
        try context.save()
        PlanMemoryEngine(context: context).carryForwardPlans(from: srcSession)
        return (context, srcSession, tgtSession)
    }

    // MARK: - Hold / reduce / bump are written to an unedited target

    /// The evidence case: hack squat 300 x 12,12,10 @2 -> hold 300; the Oct 24 target held 317.5.
    func test_holdBelowTheSeed_isWritten() throws {
        let tgt = target()
        try run(source(reps: [12, 12, 10]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
        XCTAssertEqual(tgt.plannedLoadsBySet, [300, 300, 300])
        XCTAssertFalse(tgt.planEdited, "an automatic write never marks the plan edited")
    }

    func test_holdEqualToTheTarget_isANoOp() throws {
        let tgt = target(seed: 300)
        try run(source(reps: [12, 12, 10]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
        XCTAssertEqual(tgt.plannedLoadsBySet, [300, 300, 300])
    }

    func test_holdAboveTheSeed_isWrittenToo() throws {
        let tgt = target(seed: 290)
        try run(source(reps: [12, 12, 10]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001, "the target follows the evidence in both directions")
    }

    func test_reduceOnARepCrash_isWritten() throws {
        let tgt = target()
        try run(source(reps: [6, 6, 6]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 285, accuracy: 0.001, "5% off 300")
        XCTAssertEqual(tgt.plannedLoadsBySet, [285, 285, 285])
    }

    func test_intraSessionDropOff_writesTheMinimumWorkingLoad() throws {
        let tgt = target()
        try run(source(reps: [12, 12, 12], loads: [300, 300, 250]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 250, accuracy: 0.001)
    }

    func test_bump_stillWritten() throws {
        let tgt = target(seed: 300)
        try run(source(reps: [12, 12, 12]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 302.5, accuracy: 0.001)
    }

    func test_waveNilLegacyPath_writesAHold() throws {
        let tgt = target(wave: nil)
        try run(source(wave: nil, reps: [12, 12, 10]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
    }

    func test_secondCall_isIdempotent() throws {
        let tgt = target()
        let r = try run(source(reps: [6, 6, 6]), tgt)
        PlanMemoryEngine(context: r.ctx).carryForwardPlans(from: r.srcSession)
        XCTAssertEqual(tgt.suggestedLoad, 285, accuracy: 0.001, "the value derives from the source, not the target")
    }

    // MARK: - Never written

    func test_editedPlan_isNeverWritten_holdBumpOrReduce() throws {
        for (reps, label) in [([12, 12, 10], "hold"), ([12, 12, 12], "bump"), ([6, 6, 6], "reduce")] {
            let tgt = target(edited: true)
            try run(source(reps: reps), tgt)
            XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001, "\(label): an edited plan stays as set")
            XCTAssertEqual(tgt.plannedLoadsBySet, [317.5, 317.5, 317.5], label)
            XCTAssertTrue(tgt.planEdited, label)
        }
    }

    func test_suppressingOverrideReason_writesNothing_atTheTopAndOnAHold() throws {
        for reps in [[12, 12, 12], [12, 12, 10]] {
            let tgt = target()
            try run(source(reps: reps, override: .generalFatigue), tgt)
            XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001, "\(reps)")
        }
    }

    func test_equipmentConstraint_isNotSuppressing() throws {
        let tgt = target()
        try run(source(reps: [12, 12, 10], override: .equipmentConstraint), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
    }

    // MARK: - Fixed load: the plan is the load the lifter used

    private let pushdown = "cable_tricep_rope_pushdown"

    /// Holds, a rep crash (the coach would say 95%) and the top of the range (the coach gives no load): all plan what was lifted.
    func test_fixedLoad_plansTheLoadUsed() throws {
        for reps in [[12, 12, 10], [6, 6, 6], [12, 12, 12]] {
            let tgt = target(pushdown, seed: 70)
            try run(source(pushdown, load: 60, reps: reps), tgt, context: try fixedLoadContext(pushdown))
            XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001, "\(reps)")
            XCTAssertEqual(tgt.plannedLoadsBySet, [60, 60, 60], "\(reps)")
        }
    }

    /// Lifted above the plan: the plan follows the lifter, and no further.
    func test_fixedLoad_coachNeverStepsUp() throws {
        for reps in [[12, 12, 12], [15, 15, 15]] {
            let tgt = target(pushdown, seed: 50)
            try run(source(pushdown, load: 60, reps: reps), tgt, context: try fixedLoadContext(pushdown))
            XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001, "\(reps)")
        }
    }

    /// 35, 35, 25 plans 35: the first counted working set. The same onto a blank plan, and from a source planned with no load.
    func test_fixedLoad_setsDiffer_planIsTheFirstCountedWorkingSet() throws {
        for (seed, planned) in [(27.5, 35.0), (0, 35), (27.5, 0)] {
            let tgt = target(pushdown, seed: seed)
            let src = source(pushdown, load: planned, reps: [10, 10, 10], loads: [35, 35, 25])
            try run(src, tgt, context: try fixedLoadContext(pushdown))
            XCTAssertEqual(tgt.suggestedLoad, 35, accuracy: 0.001, "target \(seed), source plan \(planned)")
            XCTAssertEqual(tgt.plannedLoadsBySet, [35, 35, 35], "target \(seed), source plan \(planned)")
            if planned == 0 { XCTAssertEqual(src.suggestedLoad, 35, accuracy: 0.001, "adopted") }
        }
    }

    func test_fixedLoad_editedPlan_painAndFlaggedSource_areLeftAlone() throws {
        let edited = target(pushdown, seed: 70, edited: true)
        try run(source(pushdown, load: 60, reps: [12, 12, 10]), edited, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(edited.suggestedLoad, 70, accuracy: 0.001, "edited")

        let sore = source(pushdown, load: 60, reps: [12, 12, 10])
        sore.setFeedbackBySet = [SetFeedback.pain.rawValue, "", ""]
        let afterPain = target(pushdown, seed: 70)
        try run(sore, afterPain, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(afterPain.suggestedLoad, 70, accuracy: 0.001, "pain")

        let flagged = target(pushdown, seed: 70)
        try run(source(pushdown, load: 60, reps: [12, 12, 10], override: .jointTenderness), flagged, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(flagged.suggestedLoad, 70, accuracy: 0.001, "temporarily reduced load")
    }

    /// Saving an older session again never puts its load over one from a later session.
    func test_fixedLoad_targetFollowsTheLatestSession_notAnOlderOneSavedAgain() throws {
        let ctx = try fixedLoadContext(pushdown)
        let older = Session(date: day(-8), status: .completed, weekIndex: 1, dayLabel: "Legs A", items: [source(pushdown, load: 50, reps: [12, 12, 10])])
        let later = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [source(pushdown, load: 60, reps: [12, 12, 10])])
        let tgt = target(pushdown, seed: 60)
        [older, later, Session(date: day(6), status: .planned, weekIndex: 3, dayLabel: "Legs A", items: [tgt])].forEach(ctx.insert)
        try ctx.save()
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: older)
        XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001)
    }

    /// The next same-day session already under way keeps its plan.
    func test_fixedLoad_startedSessionIsNotWritten() throws {
        let tgt = target(pushdown, seed: 70)
        tgt.actualReps = [10, 0, 0]; tgt.actualLoads = [70, 0, 0]
        try run(source(pushdown, load: 60, reps: [12, 12, 10]), tgt, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(tgt.suggestedLoad, 70, accuracy: 0.001)
    }

    /// A blank next session: the plan is the load used (15), not the source's plan (17.5) or a projection under it.
    func test_fixedLoad_blankTarget_takesTheLoadUsed() throws {
        let tgt = target(pushdown, seed: 0)
        let src = source(pushdown, load: 17.5, reps: [12, 12, 12], loads: [15, 15, 15])
        try run(src, tgt, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(tgt.suggestedLoad, 15, accuracy: 0.001)
        XCTAssertEqual(tgt.plannedLoadsBySet, [15, 15, 15])
    }

    /// After a rep crash the coach would seed a blank plan 5% down; a fixed load is not stepped.
    func test_fixedLoad_blankTarget_afterARepCrash_isNotSteppedDown() throws {
        let tgt = target(pushdown, seed: 0)
        try run(source(pushdown, load: 60, reps: [6, 6, 6]), tgt, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001)
    }

    /// A lift planned with no load: the lifted load becomes its plan, as for any other lift, and the next session takes it.
    func test_fixedLoad_blankSource_adoptsTheLiftedLoad() throws {
        let src = source(pushdown, load: 0, reps: [12, 12, 12], loads: [10, 10, 10])
        let tgt = target(pushdown, seed: 0)
        try run(src, tgt, context: try fixedLoadContext(pushdown))
        XCTAssertEqual(src.suggestedLoad, 10, accuracy: 0.001)
        XCTAssertEqual(tgt.plannedLoadsBySet, [10, 10, 10])
    }

    func test_fixedLoad_topSet_plansTheTopLoadUsed() throws {
        let ctx = try fixedLoadContext(pushdown)
        let src = source(pushdown, load: 60, reps: [12, 12, 10, 8], loads: [60, 60, 60, 80], targetSets: 3)
        src.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        let tgt = target(pushdown, seed: 70)
        tgt.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        tgt.plannedLoadsBySet = [70, 70, 70, 90]
        try run(src, tgt, context: ctx)
        XCTAssertEqual(tgt.plannedLoadsBySet, [60, 60, 60, 80])
    }

    /// Two top sets that differ: the first one is the load used.
    func test_fixedLoad_topSetsDiffer_planIsTheFirst() throws {
        let ctx = try fixedLoadContext(pushdown)
        let src = source(pushdown, load: 60, reps: [12, 12, 10, 8, 8], loads: [60, 60, 60, 80, 70], targetSets: 3)
        src.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 2)
        let tgt = target(pushdown, seed: 70)
        tgt.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 2)
        tgt.plannedLoadsBySet = [70, 70, 70, 90, 90]
        try run(src, tgt, context: ctx)
        XCTAssertEqual(tgt.plannedLoadsBySet, [60, 60, 60, 80, 80])
    }

    func test_deloadTarget_writesNothing() throws {
        let tgt = target(wave: "deload", seed: 180)
        try run(source(wave: nil, reps: [12, 12, 10]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 180, accuracy: 0.001)
    }

    func test_bodyweightTarget_writesNothing() throws {
        let tgt = target("pull_up", wave: nil, seed: 5)
        try run(source("pull_up", wave: nil, load: 10, reps: [8, 8, 8]), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 5, accuracy: 0.001)
    }

    func test_endOfChain_writesNothingAnywhere() throws {
        // The only later session is a different letter: no same-letter target exists.
        let ctx = try makeContext()
        let src = source(reps: [12, 12, 10])
        let other = target(wave: "c", seed: 317.5)
        let srcSession = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
        let otherSession = Session(date: day(7), status: .planned, weekIndex: 3, dayLabel: "Legs A", items: [other])
        ctx.insert(srcSession); ctx.insert(otherSession)
        try ctx.save()
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: srcSession)
        XCTAssertEqual(other.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_progressionDisabled_writesNothing() throws {
        let ctx = try makeContext()
        ctx.insert(User(units: .lb, progressionEnabled: false))
        let tgt = target()
        try run(source(reps: [12, 12, 10]), tgt, context: ctx)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_painFlag_writesNothing() throws {
        let tgt = target()
        let src = source(reps: [12, 12, 10])
        src.setFeedbackBySet = [SetFeedback.pain.rawValue, "", ""]
        try run(src, tgt)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001, "no recommendation load on a pain flag")
    }

    // MARK: - The recap shows the load carry-forward writes

    /// A lift under 200 lb with a 5 lb increment: the recap used to omit the increment and step by the base-scaled
    /// 2.5 (152.5), while carry-forward wrote 155. Both now use the profile's increment.
    func test_recapNext_equalsTheLoadCarryForwardWrites() throws {
        let ctx = try makeContext()
        ctx.insert(UserProfile(minLoadIncrement: 5))
        let src = source(load: 150, reps: [12, 12, 12])
        let tgt = target(seed: 150)
        let run = try run(src, tgt, context: ctx)
        let profile = try ctx.fetch(FetchDescriptor<UserProfile>()).first
        let recap = try XCTUnwrap(CoachingEngine.recommend(for: src, profile: profile)?.nextSuggestedLoad)
        XCTAssertEqual(tgt.suggestedLoad, 155, accuracy: 0.001)
        XCTAssertEqual(recap, tgt.suggestedLoad, accuracy: 0.001, "recap and carry-forward disagree")
        XCTAssertNotEqual(CoachingEngine.recommend(for: src)?.nextSuggestedLoad ?? 0, 155, "the old recap call was not the profile's step")
        _ = run
    }

    // MARK: - Cross-letter isolation

    func test_lowerHold_writesOnlyTheSameLetterSession() throws {
        let ctx = try makeContext()
        let w2 = target(wave: "b", seed: 317.5)   // wrong letter
        let w3 = target(wave: "c", seed: 317.5)   // wrong letter
        let w4 = target(wave: "a", seed: 317.5)
        let srcWeek1 = source(wave: "a", reps: [12, 12, 10])
        let s1 = Session(date: day(-1), status: .completed, weekIndex: 1, dayLabel: "Legs A", items: [srcWeek1])
        let s2 = Session(date: day(6), status: .planned, weekIndex: 2, dayLabel: "Legs A", items: [w2])
        let s3 = Session(date: day(13), status: .planned, weekIndex: 3, dayLabel: "Legs A", items: [w3])
        let s4 = Session(date: day(20), status: .planned, weekIndex: 4, dayLabel: "Legs A", items: [w4])
        for s in [s1, s2, s3, s4] { ctx.insert(s) }
        try ctx.save()
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: s1)
        XCTAssertEqual(w2.suggestedLoad, 317.5, accuracy: 0.001)
        XCTAssertEqual(w3.suggestedLoad, 317.5, accuracy: 0.001)
        XCTAssertEqual(w4.suggestedLoad, 300, accuracy: 0.001, "only the same-letter anchor takes the lower hold")
    }

    // MARK: - Incomplete evidence

    func test_oneOfThreeSetsLogged_writesNothing() throws {
        let tgt = target()
        try run(source(reps: [12], targetSets: 3), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_twoOfThreeSetsLogged_writesNothing() throws {
        let tgt = target()
        try run(source(reps: [12, 12], targetSets: 3), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    /// Every prescribed set is evidence (no cap at 3): a 4-set item with 3 logged is incomplete and writes nothing.
    func test_fourSetItem_withThreeSetsLogged_isIncompleteEvidence() throws {
        let tgt = target(sets: 4)
        try run(source(reps: [12, 12, 10], targetSets: 4), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_threeOfThreeSets_writes() throws {
        let tgt = target()
        try run(source(reps: [12, 12, 10], targetSets: 3), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
    }

    func test_singleSetItem_oneLoggedSet_writes() throws {
        let tgt = target(sets: 1)
        try run(source(reps: [10], targetSets: 1), tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
    }

    // MARK: - Ramped sets

    /// A light warm-up (< 50% of the session max) is not a working set: 100, then 3 x 300.
    func test_warmupIsNotCounted_threeWorkingSetsAfterIt_writes() throws {
        let tgt = target()
        let src = source(reps: [10, 12, 12, 10], loads: [100, 300, 300, 300], targetSets: 3)
        try run(src, tgt)
        XCTAssertEqual(tgt.suggestedLoad, 300, accuracy: 0.001)
    }

    func test_warmupPlusOneWorkingSet_isIncompleteEvidence() throws {
        let tgt = target()
        let src = source(reps: [10, 12], loads: [100, 300], targetSets: 3)
        try run(src, tgt)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001, "1 working set of 3 is not enough")
    }

    /// A true ramp (250, 275, 300 — all >= 50% of the max) is three working sets; the
    /// recommendation steps off the last, heaviest one.
    func test_rampedWorkingSets_stepOffTheLastSet() throws {
        let tgt = target(seed: 280)
        let src = source(reps: [12, 12, 12], loads: [250, 275, 300], targetSets: 3)
        try run(src, tgt)
        XCTAssertEqual(tgt.suggestedLoad, 302.5, accuracy: 0.001)
    }

    // MARK: - The helper the guard and the engine share

    func test_primaryEvidenceHelper_matchesTheRule() {
        XCTAssertEqual(CoachingEngine.requiredPrimarySets(for: source(reps: [1], targetSets: 1)), 1)
        XCTAssertEqual(CoachingEngine.requiredPrimarySets(for: source(reps: [1], targetSets: 3)), 3)
        XCTAssertEqual(CoachingEngine.requiredPrimarySets(for: source(reps: [1], targetSets: 5)), 5, "every prescribed set")
        XCTAssertFalse(CoachingEngine.hasSufficientPrimaryEvidence(source(reps: [12, 12], targetSets: 3)))
        XCTAssertFalse(CoachingEngine.hasSufficientPrimaryEvidence(source(reps: [12, 12, 12], targetSets: 5)))
        let added = source(reps: [12, 12, 12], targetSets: 5); added.prescribedSets = 3   // two sets the lifter added
        XCTAssertEqual(CoachingEngine.requiredPrimarySets(for: added), 3)
        XCTAssertTrue(CoachingEngine.hasSufficientPrimaryEvidence(added))
    }

    // MARK: - Message == stored value

    /// Mirrors SessionView's resolution of the target state.
    private func target(for srcSession: Session, _ src: SessionItem, in ctx: ModelContext) throws -> CoachingEngine.CarryForwardTarget {
        let all = try ctx.fetch(FetchDescriptor<Session>())
        guard let t = PlanMemoryEngine.nextTargetItem(for: src, after: srcSession, in: all) else { return .endOfChain }
        let hasPlan = t.suggestedLoad != 0 || t.plannedLoadsBySet.contains { $0 != 0 }
        return t.planEdited && hasPlan ? .existsEdited : .exists
    }

    private func message(_ src: SessionItem, _ state: CoachingEngine.CarryForwardTarget,
                         profile: UserProfile? = nil) throws -> String {
        try XCTUnwrap(CoachingEngine.recommend(
            for: src, minLoadIncrement: 2.5, carryForwardTarget: state,
            isProgressionExempt: UserProfile.isProgressionExempt(exerciseId: src.exerciseId, profile: profile)
        )).message
    }

    /// The load a "Next Week B: <n>" promise names.
    private func promisedLoad(_ message: String) -> Double? {
        guard let r = message.range(of: #"Next Week B: ([0-9]+(\.[0-9]+)?)"#, options: .regularExpression) else { return nil }
        return Double(message[r].dropFirst("Next Week B: ".count))
    }

    func test_message_hold_namesTheStoredLoad() throws {
        let tgt = target()
        let r = try run(source(reps: [12, 12, 10]), tgt)
        let src = r.srcSession.items[0]
        let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx))
        XCTAssertTrue(msg.hasSuffix("Next Week B: 300, same load, reps-first."), msg)
        XCTAssertEqual(try XCTUnwrap(promisedLoad(msg)), tgt.suggestedLoad, accuracy: 0.001)
    }

    func test_message_bump_namesTheStoredLoad() throws {
        let tgt = target(seed: 300)
        let r = try run(source(reps: [12, 12, 12]), tgt)
        let src = r.srcSession.items[0]
        let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx))
        XCTAssertEqual(try XCTUnwrap(promisedLoad(msg)), tgt.suggestedLoad, accuracy: 0.001, msg)
    }

    func test_message_reduce_namesTheStoredLoad() throws {
        let tgt = target()
        let r = try run(source(reps: [6, 6, 6]), tgt)
        let src = r.srcSession.items[0]
        let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx))
        XCTAssertTrue(msg.contains("Next Week B: 285."), msg)
        XCTAssertEqual(try XCTUnwrap(promisedLoad(msg)), tgt.suggestedLoad, accuracy: 0.001)
        XCTAssertFalse(msg.contains("next session"), msg)
    }

    func test_message_editedTarget_makesNoNumericPromise_andTheStoredLoadIsUntouched() throws {
        for reps in [[12, 12, 10], [12, 12, 12], [6, 6, 6]] {
            let tgt = target(edited: true)
            let r = try run(source(reps: reps), tgt)
            let src = r.srcSession.items[0]
            let state = try target(for: r.srcSession, src, in: r.ctx)
            guard case .existsEdited = state else { return XCTFail("expected .existsEdited, got \(state)") }
            let msg = try message(src, state)
            XCTAssertTrue(msg.contains("Your edited plan for Next Week B stays as set."), "\(reps): \(msg)")
            XCTAssertNil(promisedLoad(msg), "\(reps): \(msg)")
            XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
        }
    }

    func test_message_endOfChain_makesNoPromise_andNothingIsWritten() throws {
        let ctx = try makeContext()
        let src = source(reps: [12, 12, 10])
        let other = target(wave: "c", seed: 317.5)
        let srcSession = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
        let otherSession = Session(date: day(7), status: .planned, weekIndex: 3, dayLabel: "Legs A", items: [other])
        ctx.insert(srcSession); ctx.insert(otherSession)
        try ctx.save()
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: srcSession)
        let state = try target(for: srcSession, src, in: ctx)
        guard case .endOfChain = state else { return XCTFail("expected .endOfChain, got \(state)") }
        for reps in [[12, 12, 10], [12, 12, 12], [6, 6, 6]] {
            let msg = try message(source(reps: reps), .endOfChain)
            XCTAssertFalse(msg.contains("Next Week"), "\(reps): \(msg)")
            XCTAssertFalse(msg.contains("same load, reps-first"), "\(reps): \(msg)")
        }
        XCTAssertEqual(other.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_message_exempt_neverClaimsALoweringOrALanding() throws {
        let pushdown = "cable_tricep_rope_pushdown"
        for reps in [[12, 12, 10], [6, 6, 6]] {
            let tgt = target(pushdown, seed: 70)
            let r = try run(source(pushdown, load: 60, reps: reps), tgt, context: try fixedLoadContext(pushdown))
            let src = r.srcSession.items[0]
            let profile = try r.ctx.fetch(FetchDescriptor<UserProfile>()).first
            let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx), profile: profile)
            let lower = msg.lowercased()
            for banned in ["next week", "next session", "lowered", "same load", "stays as set"] {
                XCTAssertFalse(lower.contains(banned), "\(reps): \(msg)")
            }
            XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001, "planned at the load used, not the coach's lowering")
        }
    }

    /// The incomplete-evidence guard blocks the write, so the message must not promise one.
    func test_message_incompleteEvidence_makesNoLandingClaim() throws {
        let tgt = target()
        let r = try run(source(reps: [12, 12], loads: [300, 250], targetSets: 3), tgt)
        let src = r.srcSession.items[0]
        let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx))
        XCTAssertFalse(msg.contains("starts at"), msg)
        XCTAssertFalse(msg.contains("Next Week"), msg)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_message_flaggedSourceHold_makesNoLandingClaim() throws {
        let tgt = target()
        let r = try run(source(reps: [12, 12, 10], override: .generalFatigue), tgt)
        let src = r.srcSession.items[0]
        let msg = try message(src, try target(for: r.srcSession, src, in: r.ctx))
        XCTAssertFalse(msg.contains("Next Week"), msg)
        XCTAssertEqual(tgt.suggestedLoad, 317.5, accuracy: 0.001)
    }

    func test_message_holdSuffix_waveless_readsNextSession() throws {
        let msg = try message(source(wave: nil, reps: [12, 12, 10]), .exists)
        XCTAssertTrue(msg.hasSuffix("Next session: 300, same load, reps-first."), msg)
    }

    func test_message_unresolved_holdMakesNoClaim() throws {
        let msg = try message(source(reps: [12, 12, 10]), .unresolved)
        XCTAssertFalse(msg.contains("same load, reps-first"), msg)
    }
}

// MARK: - Empty-target seeding on incomplete evidence

extension CarryForwardWritesHoldsTests {

    /// An empty target: no plan, no load.
    private func emptyTarget(wave: String? = "b", sets: Int = 3) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: "leg_extension", targetReps: 12, targetSets: sets, targetRIR: 2,
                            suggestedLoad: 0, waveRaw: wave, repMin: 10, repMax: 12)
        i.plannedLoadsBySet = Array(repeating: 0, count: sets)
        return i
    }

    private func loggedSource(load: Double, reps: [Int], planned: Int, rir: Int = 1) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: "leg_extension", targetReps: 12, targetSets: planned,
                            targetRIR: 2, suggestedLoad: load, waveRaw: "b", repMin: 10, repMax: 12)
        i.actualReps = reps + Array(repeating: 0, count: planned - reps.count)
        i.actualLoads = Array(repeating: load, count: reps.count) + Array(repeating: 0, count: planned - reps.count)
        i.actualRIRs = Array(repeating: rir, count: planned)
        i.plannedLoadsBySet = Array(repeating: load, count: planned)
        i.setFeedbackBySet = Array(repeating: "", count: planned)
        return i
    }

    private func seed(_ src: SessionItem, into tgt: SessionItem) throws {
        let context = try makeContextForSeedTests()
        let s = Session(date: Calendar.current.date(byAdding: .day, value: -1, to: Date())!, status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
        let t = Session(date: Calendar.current.date(byAdding: .day, value: 20, to: Date())!, status: .planned, weekIndex: 5, dayLabel: "Legs A", items: [tgt])
        context.insert(s); context.insert(t)
        try context.save()
        PlanMemoryEngine(context: context).carryForwardPlans(from: s)
    }

    private func makeContextForSeedTests() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        return ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
    }

    /// The DB row: 60 x 20, one of three sets logged, a huge e1RM from the 20 reps -> 65 was seeded into the empty target.
    func test_emptyTarget_incompleteEvidence_seedsTheLastLoadWithoutABump() throws {
        let tgt = emptyTarget()
        try seed(loggedSource(load: 60, reps: [20], planned: 3), into: tgt)
        XCTAssertEqual(tgt.suggestedLoad, 60, accuracy: 0.001, "last load, no bump")
        XCTAssertEqual(tgt.plannedLoadsBySet, [60, 60, 60])
    }

    func test_emptyTarget_incompleteEvidence_twoOfThree_doesNotBump() throws {
        let tgt = emptyTarget()
        try seed(loggedSource(load: 60, reps: [20, 20], planned: 3), into: tgt)
        XCTAssertLessThanOrEqual(tgt.suggestedLoad, 60)
        XCTAssertGreaterThan(tgt.suggestedLoad, 0)
    }

    /// Complete evidence still seeds as before (the guard is for incomplete sessions only).
    func test_emptyTarget_completeEvidence_isNotHeldBackByTheGuard() throws {
        let tgt = emptyTarget()
        try seed(loggedSource(load: 60, reps: [20, 20, 20], planned: 3, rir: 3), into: tgt)
        XCTAssertGreaterThanOrEqual(tgt.suggestedLoad, 60)
    }
}
