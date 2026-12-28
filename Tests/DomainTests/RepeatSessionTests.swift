import XCTest
import SwiftData
@testable import ElitePerformance

// MARK: - Add Session's Repeat list

@MainActor
final class RepeatSessionTests: SkipSessionTestCase {

    /// A program session (it has an index), so the block's other sessions count as added.
    func programBlock(_ ctx: ModelContext, status: MesoStatus = .active, start: Date? = nil) -> MesoBlock {
        let b = block(ctx, start: start); b.status = status
        let s = session(ctx, b, start ?? at(12, 11), item()); s.programIndex = 1
        return b
    }

    @discardableResult
    func added(_ ctx: ModelContext, _ b: MesoBlock, _ date: Date, _ name: String, reps: Int? = 8, load: Double = 100, id: String = "bench_press") -> Session {
        let i = item(load, id: id); done(i, reps: reps, load: load)
        let s = session(ctx, b, date, label: name, i, status: .completed); s.completedAt = date
        return s
    }

    func test_theList_isOnePerName_newestFirst_fromEveryBlock_andOnlyNamedAddedPerformedSessions() throws {
        let ctx = try context()
        let old = programBlock(ctx, status: .archived, start: at(10, 1)), now = programBlock(ctx)
        added(ctx, old, at(10, 5, 9), "Athletic"); added(ctx, old, at(10, 9, 9), "Arms")
        let latest = added(ctx, now, at(12, 14, 9), "Athletic")
        added(ctx, now, at(12, 15, 9), "Extra Session"); added(ctx, now, at(12, 16, 9), "Extra Session 2")
        added(ctx, now, at(12, 17, 9), "Never trained", reps: nil)
        added(ctx, now, at(12, 17, 15), "  ")
        added(ctx, now, at(12, 18, 9), "Upper B").programIndex = 2                 // the program's own
        let unnumbered = block(ctx, start: at(8, 1)); added(ctx, unnumbered, at(8, 2, 9), "Push A")   // old data: nothing tells an added session apart
        try ctx.save()
        let options = AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>()))
        XCTAssertEqual(options.map(\.name), ["Athletic", "Arms"])
        XCTAssertTrue(options[0].source === latest, "the latest version is the one copied")
    }

    func test_create_copiesThePlanOnly_andTakesTheLastLoadUsedOnAnyDay() throws {
        let ctx = try context(); let b = programBlock(ctx)
        let src = added(ctx, b, at(12, 14, 9), "Athletic", load: 100)
        let i = src.items[0]; i.plannedRepsBySet = [8, 7, 6, 0]; i.coachNote = "x"; i.sessionNote = "y"; i.setFeedbackBySet = ["soreness", "", ""]; i.waveRaw = "a"
        src.sessionNotes = "z"
        added(ctx, b, at(12, 16, 9), "Upper B", load: 110).programIndex = 2
        let skipped = added(ctx, b, at(12, 17, 9), "Upper C", reps: nil); skipped.programIndex = 3; skipped.items[0].suggestedLoad = 130
        try ctx.save()
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>())).first)
        let s = try AddedSessionRepeat.create(option, on: at(12, 20, 17), week: 2, meso: b, in: ctx)
        XCTAssertEqual(s.date, at(12, 20)); XCTAssertEqual(s.status, .planned); XCTAssertEqual(s.dayLabel, "Athletic"); XCTAssertEqual(s.weekIndex, 2)
        XCTAssertNil(s.programIndex); XCTAssertNil(s.sessionNotes); XCTAssertFalse(SessionEditSafety.hasLoggedData(s))
        let n = s.items[0]
        XCTAssertEqual([n.targetSets, n.targetReps, n.targetRIR, n.repMin, n.repMax], [3, 8, 2, 6, 8])
        XCTAssertEqual(n.plannedRepsBySet, [8, 7, 6]); XCTAssertEqual(n.plannedRIRsBySet, [2, 2, 2])
        XCTAssertEqual(n.plannedLoadsBySet, [110, 110, 110], "last used on Upper B; the skipped Upper C's plan was never lifted")
        XCTAssertEqual(n.suggestedLoad, 110)
        XCTAssertNil(n.coachNote); XCTAssertEqual(n.sessionNote, "y", "the lift's note comes along"); XCTAssertNil(n.waveRaw)
    }

    func test_aTakenDayIsRefused_andASkippedSessionDoesNotHoldItsDay() throws {
        let ctx = try context(); let b = programBlock(ctx); added(ctx, b, at(12, 14, 9), "Athletic")
        let planned = session(ctx, b, at(12, 20), item()); planned.programIndex = 2; try ctx.save()
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>())).first)
        let before = try ctx.fetchCount(FetchDescriptor<Session>())
        XCTAssertThrowsError(try AddedSessionRepeat.create(option, on: at(12, 20, 9), week: 1, meso: b, in: ctx)) { XCTAssertEqual($0 as? AddedSessionRepeat.RepeatError, .dayTaken) }
        XCTAssertEqual(try ctx.fetchCount(FetchDescriptor<Session>()), before)
        try SessionItemEditService.skipUnlogged(planned, in: ctx)
        XCTAssertNoThrow(try AddedSessionRepeat.create(option, on: at(12, 20, 9), week: 1, meso: b, in: ctx))
    }

    // MARK: "vs last time" across blocks

    func test_vsLastTime_reachesAnEarlierBlock_forANamedAddedSessionOnly() throws {
        let ctx = try context()
        let old = programBlock(ctx, status: .archived, start: at(10, 1)), now = programBlock(ctx)
        added(ctx, old, at(10, 5, 9), "Athletic", reps: 7); added(ctx, old, at(10, 6, 9), "Extra Session"); added(ctx, old, at(10, 7, 9), "Upper B").programIndex = 2
        added(ctx, old, at(10, 8, 9), "Arms")
        let athletic = added(ctx, now, at(12, 14, 9), "Athletic"), extra = added(ctx, now, at(12, 15, 9), "Extra Session")
        let program = added(ctx, now, at(12, 16, 9), "Upper B"); program.programIndex = 2
        let clash = added(ctx, now, at(12, 17, 9), "Arms"); clash.programIndex = 3        // a program day that happens to share an added name
        try ctx.save()
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let c = try XCTUnwrap(SessionRecapComparison.make(for: athletic, allSessions: all))
        XCTAssertEqual([c.matchedTodayReps, c.matchedLastReps], [24, 21])
        XCTAssertNil(SessionRecapComparison.make(for: extra, allSessions: all), "an automatic label is no name")
        XCTAssertNil(SessionRecapComparison.make(for: program, allSessions: all), "a program day still compares inside its block")
        XCTAssertNil(SessionRecapComparison.make(for: clash, allSessions: all))
        let later = added(ctx, now, at(12, 18, 9), "Athletic"); try ctx.save()
        XCTAssertEqual(try XCTUnwrap(SessionRecapComparison.make(for: later, allSessions: try ctx.fetch(FetchDescriptor<Session>()))).matchedLastReps, 24, "the most recent one wins")
    }

    // MARK: Coach note

    /// Logs 3 x 8 at 100 (the top of 6-8) on the session's one lift, through the session screen, and returns the note.
    private func noteAfterLogging(_ s: Session, _ ctx: ModelContext) throws -> String {
        let vm = SessionScreenViewModel(session: s)
        for n in 0..<3 {
            vm.exercises[0].sets[n].actualLoadText = "100"; vm.exercises[0].sets[n].actualRepsText = "8"; vm.exercises[0].sets[n].actualRIR = 2
            vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: n + 1, context: ctx)
        }
        return vm.exercises[0].coachMessage
    }

    func test_theCoachNote_promisesNothing_whenAnAddedSessionHasNoLaterOne() throws {
        let ctx = try context(); pin(at(12, 18, 18)); let b = programBlock(ctx)
        let athletic = session(ctx, b, at(12, 18), label: "Athletic", item()); try ctx.save()
        let note = try noteAfterLogging(athletic, ctx)
        XCTAssertTrue(note.contains("increase earned"), note)
        XCTAssertTrue(note.hasSuffix("No later session is planned to take it, so set the load yourself next time."), note)
        XCTAssertFalse(note.contains("next block"), note)
        XCTAssertEqual(athletic.items[0].coachNote, note, "and that is what is stored")
    }

    func test_theCoachNote_isUnchanged_onAProgramDay_andWhenALaterNamesakeIsPlanned() throws {
        let ctx = try context(); pin(at(12, 18, 18)); let b = programBlock(ctx)
        let program = session(ctx, b, at(12, 18), label: "Upper B", item()); program.programIndex = 2
        let athletic = session(ctx, b, at(12, 17), label: "Athletic", item()); session(ctx, b, at(12, 24), week: 2, label: "Athletic", item()); try ctx.save()
        XCTAssertTrue(try noteAfterLogging(program, ctx).hasSuffix("That carries into your next block."))
        let note = try noteAfterLogging(athletic, ctx)
        XCTAssertTrue(note.contains("Next session: 102.5"), note)
    }

    func test_aTopSetComesAlong() throws {
        let ctx = try context(); let b = programBlock(ctx)
        let i = added(ctx, b, at(12, 14, 9), "Heavy").items[0]
        i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1); i.topRepMin = 3; i.topRepMax = 5; i.topRIR = 1
        i.plannedRepsBySet = [8, 8, 8, 3]; i.plannedLoadsBySet = [100, 100, 100, 120]; i.plannedRIRsBySet = [2, 2, 2, 1]
        i.actualReps = [8, 8, 8, 4]; i.actualLoads = [100, 100, 100, 125]; try ctx.save()
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>())).first)
        let n = try AddedSessionRepeat.create(option, on: at(12, 20), week: 1, meso: b, in: ctx).items[0]
        XCTAssertEqual(n.plannedLoadsBySet, [102.5, 102.5, 102.5, 125], "the back-offs earned a step; the top set held"); XCTAssertEqual(n.plannedRepsBySet, [8, 8, 8, 3])
        XCTAssertEqual(n.setRolesBySet, i.setRolesBySet); XCTAssertEqual([n.topRepMin, n.topRepMax, n.topRIR], [3, 5, 1])
    }
}

// MARK: - On Angela's Dec 25 backup

@MainActor
final class RepeatSessionRealBackupTests: SkipSessionTestCase {
    func load() throws -> ModelContext {
        let path = NSHomeDirectory().components(separatedBy: "/Library").first! + "/Downloads/ElitePerformance_Backup_v1_2026-12-25_15-40-28.json"
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("no Dec 25 backup in Downloads") }
        let ctx = try context()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: keep.last!)
        return ctx
    }

    func all(_ ctx: ModelContext) throws -> [Session] { try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)])) }
    func shape(_ s: Session) -> [String] {
        s.items.sorted { $0.order < $1.order }.map { "\($0.order) \($0.exerciseId) \($0.targetSets)x\($0.targetReps) \($0.repMin ?? -1)-\($0.repMax ?? -1) rir \($0.targetRIR) \($0.plannedRepsBySet.prefix($0.targetSets))" }
    }
    /// Dec 19's loads, by lift, as logged (0 = no load).
    func used(_ s: Session) -> [Double] { s.items.sorted { $0.order < $1.order }.map { $0.actualLoads.prefix($0.targetSets).last ?? 0 } }
    func planned(_ s: Session) -> [Double] { s.items.sorted { $0.order < $1.order }.map(\.suggestedLoad) }
    /// Dec 19's loads with the two steps its coach notes earned: the kettle walk 25 -> 30, the hip band 17.5 -> 20.
    let earnedAfterDec19: [Double] = [0, 0, 0, 0, 0, 30, 0, 20]

    func test_repeatOffersAthletic_andTheNewSessionMatchesDec19() throws {
        let ctx = try load(); pin(at(12, 26, 9))
        let sessions = try all(ctx), dec19 = try XCTUnwrap(sessions.last { $0.dayLabel == "Athletic" })
        XCTAssertTrue(cal.isDate(dec19.date, inSameDayAs: at(12, 19)))
        let options = AddedSessionRepeat.options(in: sessions)
        XCTAssertEqual(options.map(\.name), ["Athletic"]); XCTAssertTrue(options[0].source === dec19)
        let block = try XCTUnwrap(dec19.meso)
        // Today has Lower C: Rest today first, as she does.
        XCTAssertThrowsError(try AddedSessionRepeat.create(options[0], on: at(12, 26, 9), week: 5, meso: block, in: ctx))
        _ = try SessionItemEditService.applySlide(SessionItemEditService.planRestToday(meso: block, context: ctx, now: at(12, 26, 9)), in: ctx)
        let s = try AddedSessionRepeat.create(options[0], on: at(12, 26, 9), week: 5, meso: block, in: ctx)
        XCTAssertEqual(s.items.count, 8); XCTAssertEqual(shape(s), shape(dec19)); XCTAssertEqual(planned(s), earnedAfterDec19)
        XCTAssertEqual(planned(s).filter { $0 > 0 }, [30, 20])
    }

    func test_itWorksInANewBlockMadeByStartNextMeso_andALaunchKeepsIt() throws {
        let ctx = try load(); let now = at(12, 26, 9); pin(now)
        let old = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let dec19 = try XCTUnwrap(try all(ctx).last { $0.dayLabel == "Athletic" })
        let block = try SessionItemEditService.startNextMeso(SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: at(12, 28), endOldMesoNow: true, context: ctx, now: now), in: ctx).meso
        XCTAssertFalse(block.sessions.contains { $0.dayLabel == "Athletic" })
        let options = AddedSessionRepeat.options(in: try all(ctx))
        XCTAssertEqual(options.map(\.name), ["Athletic"])
        let day = cal.date(from: DateComponents(year: 2027, month: 1, day: 2))!          // Saturday of its first week
        let s = try AddedSessionRepeat.create(options[0], on: day, week: 1, meso: block, in: ctx)
        XCTAssertEqual(shape(s), shape(dec19)); XCTAssertEqual(planned(s), earnedAfterDec19); XCTAssertTrue(s.meso === block)
        XCTAssertTrue(LastSameLetterPerformance.lastSession(for: s, allSessions: try all(ctx))?.session === dec19, "vs last time finds the one in the old block")
        StartupBackfills.run(using: keep.last!)
        let again = try XCTUnwrap(try all(ModelContext(keep.last!)).last { $0.dayLabel == "Athletic" })
        XCTAssertEqual(again.id, s.id); XCTAssertEqual(planned(again), earnedAfterDec19, "the launch pass leaves the loads alone")
    }
}

// MARK: - Repeat: prescribed sets, notes, the coach's result

@MainActor
final class RepeatTakesThePlanOfTheSourceTests: SkipSessionTestCase {
    private func programBlock(_ ctx: ModelContext) -> MesoBlock {
        let b = block(ctx)
        session(ctx, b, at(12, 11), item()).programIndex = 1
        return b
    }

    /// A finished "Athletic" with three sets logged at 8 reps (the top of 6-8) on 100.
    @discardableResult
    private func athletic(_ ctx: ModelContext, _ b: MesoBlock, _ date: Date) -> Session {
        let i = item(); done(i, reps: 8)
        let s = session(ctx, b, date, label: "Athletic", i, status: .completed); s.completedAt = date
        return s
    }

    private func repeated(_ ctx: ModelContext, _ b: MesoBlock) throws -> SessionItem {
        try ctx.save(); pin(at(12, 20, 9))
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>())).first)
        return try AddedSessionRepeat.create(option, on: at(12, 20), week: 2, meso: b, in: ctx).items[0]
    }

    func test_theSetCountIsThePrescribedOne() throws {
        let ctx = try context(), b = programBlock(ctx)
        let i = athletic(ctx, b, at(12, 14, 9)).items[0]
        i.targetSets = 2; i.prescribedSets = 3                         // as a session cut short leaves it
        let n = try repeated(ctx, b)
        XCTAssertEqual([n.targetSets, n.effectivePrescribedSets, n.plannedRepsBySet.count, n.plannedLoadsBySet.count], [3, 3, 3, 3])
    }

    func test_theNotesComeAlong_andTheVerdictDoesNot() throws {
        let ctx = try context(), b = programBlock(ctx)
        let i = athletic(ctx, b, at(12, 14, 9)).items[0]
        i.sessionNote = "seat 4"; i.prescriptionNotes = "slow down"; i.intensifierNotes = "last set"; i.coachNote = "x"
        let n = try repeated(ctx, b)
        XCTAssertEqual([n.sessionNote, n.prescriptionNotes, n.intensifierNotes], ["seat 4", "slow down", "last set"])
        XCTAssertNil(n.coachNote)
    }

    func test_theCopyTakesTheLoadTheCoachEarnedFromTheSource() throws {
        let ctx = try context(), b = programBlock(ctx)
        athletic(ctx, b, at(12, 14, 9))
        let n = try repeated(ctx, b)
        XCTAssertEqual(n.suggestedLoad, 102.5); XCTAssertEqual(n.plannedLoadsBySet, [102.5, 102.5, 102.5])
        StartupBackfills.run(using: keep.last!)
        let again = try XCTUnwrap(try ModelContext(keep.last!).fetch(FetchDescriptor<Session>()).first { $0.dayLabel == "Athletic" && $0.status == .planned })
        XCTAssertEqual(again.items[0].suggestedLoad, 102.5, "the launch pass leaves it")
    }

    func test_aSourceWithPainKeepsTheLoadLastUsed() throws {
        let ctx = try context(), b = programBlock(ctx)
        athletic(ctx, b, at(12, 14, 9)).items[0].setFeedbackBySet = ["pain", "", ""]
        XCTAssertEqual(try repeated(ctx, b).suggestedLoad, 100)
    }
}

// MARK: - Repeat never steps a lift that is fixed-load or held

@MainActor
final class RepeatKeepsTheLoadUsedTests: SkipSessionTestCase {
    /// "Athletic" logged 3 x `reps` at 100, then the same lift done later on a program day at 110. Repeat makes the next Athletic.
    private func repeated(reps: Int, fixedLoad: Bool, maxLoad: Double? = nil, laterDay: Bool = true) throws -> SessionItem {
        let ctx = try context(), b = block(ctx)
        session(ctx, b, at(12, 11), item()).programIndex = 1
        if fixedLoad || maxLoad != nil {
            let p = UserProfile(); ctx.insert(p)
            if fixedLoad { p.exemptExerciseIds = ["bench_press"] }
            if let maxLoad { p.maxLoadByExercise = ["bench_press": maxLoad] }
        }
        for (date, label, load) in [(at(12, 14, 9), "Athletic", 100.0), (at(12, 16, 9), "Upper B", 110.0)] where laterDay || label == "Athletic" {
            let i = item(load); done(i, reps: reps, load: load)
            let s = session(ctx, b, date, label: label, i, status: .completed); s.completedAt = date
            if label == "Upper B" { s.programIndex = 2 }
        }
        try ctx.save(); pin(at(12, 20, 9))
        let option = try XCTUnwrap(AddedSessionRepeat.options(in: try ctx.fetch(FetchDescriptor<Session>())).first)
        return try AddedSessionRepeat.create(option, on: at(12, 20), week: 2, meso: b, in: ctx).items[0]
    }

    func test_aFixedLoadLiftCopiesTheLoadUsed() throws {
        let n = try repeated(reps: 8, fixedLoad: true)
        XCTAssertEqual(n.suggestedLoad, 110); XCTAssertEqual(n.plannedLoadsBySet, [110, 110, 110])
    }

    func test_aCappedLiftCopiesTheLoadUsed_notThePartOfAStepUpToItsMax() throws {
        let n = try repeated(reps: 8, fixedLoad: false, maxLoad: 101, laterDay: false)
        XCTAssertEqual(n.suggestedLoad, 100); XCTAssertEqual(n.plannedLoadsBySet, [100, 100, 100])
    }

    func test_aHeldLiftCopiesTheLoadUsed() throws {
        let n = try repeated(reps: 7, fixedLoad: false)
        XCTAssertEqual(n.suggestedLoad, 110); XCTAssertEqual(n.plannedLoadsBySet, [110, 110, 110])
    }
}
