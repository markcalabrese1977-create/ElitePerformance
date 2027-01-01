import XCTest
import SwiftData
import CoreData
import Combine
import SwiftUI
@testable import ElitePerformance

/// A set is logged only when Log is tapped (or Skip). What is typed or switched on before that is a draft: no save writes it as work done,
/// it survives a reload and a restart, and only the session screen ever reads it.
@MainActor
final class DraftInputTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws { sandbox.restore() }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    private func item(_ id: String, order: Int, load: Double = 100) -> SessionItem {
        let i = SessionItem(order: order, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 10)
        i.plannedRepsBySet = [8, 8, 8]
        i.plannedLoadsBySet = [load, load, load]
        i.plannedRIRsBySet = [2, 2, 2]
        return i
    }

    private struct World {
        let container: ModelContainer
        let ctx: ModelContext
        let today: Session
        let next: Session
        var bench: SessionItem { today.items.first { $0.order == 1 }! }
        var curl: SessionItem { today.items.first { $0.order == 2 }! }
    }

    private func make(url: URL? = nil) throws -> World {
        let config = url.map { ModelConfiguration(url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: config)
        keep.append(c)
        let ctx = ModelContext(c)
        let today = Session(date: day(0), status: .planned, weekIndex: 1, dayLabel: "Upper A",
                            items: [item("bench_press", order: 1), item("barbell_curl", order: 2, load: 50)])
        let next = Session(date: day(7), status: .planned, weekIndex: 2, dayLabel: "Upper A",
                           items: [item("bench_press", order: 1), item("barbell_curl", order: 2, load: 50)])
        ctx.insert(today); ctx.insert(next)
        try ctx.save()
        return World(container: c, ctx: ctx, today: today, next: next)
    }

    /// Types into set `n` of exercise row `e` everything a row can take, without logging it.
    private func type(_ vm: SessionScreenViewModel, _ e: Int, set n: Int, load: String = "142.5", reps: String = "9", rir: String = "1") {
        let id = vm.exercises[e].id
        vm.updateActualLoad(exerciseID: id, setIndex: n, text: load)
        vm.updateActualReps(exerciseID: id, setIndex: n, text: reps)
        vm.updateActualRIR(exerciseID: id, setIndex: n, text: rir)
        vm.updateRestPauseToggle(exerciseID: id, setIndex: n, isOn: true)
        vm.updateRestPausePattern(exerciseID: id, setIndex: n, text: "9+3")
        vm.updateDropSetToggle(exerciseID: id, setIndex: n, isOn: true)
        vm.updateDropSetLoad(exerciseID: id, setIndex: n, dropIndex: 0, text: "95")
        vm.updateDropSetReps(exerciseID: id, setIndex: n, dropIndex: 0, text: "12")
        vm.flushDrafts()          // the pause in typing
    }

    private func log(_ vm: SessionScreenViewModel, _ e: Int, set n: Int, _ ctx: ModelContext) {
        vm.handleSetLogged(exerciseID: vm.exercises[e].id, setIndex: n, context: ctx)
    }

    /// Nothing of set `n` is stored as done.
    private func assertNotLogged(_ item: SessionItem, set n: Int, file: StaticString = #filePath, line: UInt = #line) {
        let i = n - 1
        func at<T>(_ a: [T], _ fallback: T) -> T { i < a.count ? a[i] : fallback }
        XCTAssertEqual(at(item.actualReps, 0), 0, "reps", file: file, line: line)
        XCTAssertEqual(at(item.actualLoads, 0), 0, "load", file: file, line: line)
        XCTAssertNil(RIREntry.recorded(item, at: i), "RIR", file: file, line: line)
        XCTAssertFalse(at(item.usedRestPauseFlags, false), "rest-pause", file: file, line: line)
        XCTAssertEqual(at(item.restPausePatternsBySet, ""), "", "pattern", file: file, line: line)
        XCTAssertEqual(at(item.dropSetPatternsBySet, ""), "", "drops", file: file, line: line)
    }

    /// The row still shows what was typed, unlogged.
    private func assertTyped(_ vm: SessionScreenViewModel, _ e: Int, set n: Int, load: String = "142.5", file: StaticString = #filePath, line: UInt = #line) {
        guard let s = vm.exercises[e].sets.first(where: { $0.index == n }) else { return XCTFail("no row \(n)", file: file, line: line) }
        XCTAssertEqual(s.status, .notStarted, file: file, line: line)
        XCTAssertEqual(s.actualLoadText, load, file: file, line: line)
        XCTAssertEqual(s.actualRepsText, "9", file: file, line: line)
        XCTAssertEqual(s.actualRIR, 1, file: file, line: line)
        XCTAssertTrue(s.usedRestPause, file: file, line: line)
        XCTAssertEqual(s.restPausePattern, "9+3", file: file, line: line)
        XCTAssertTrue(s.usedDropSet, file: file, line: line)
        XCTAssertEqual(s.dropSets.map(\.repsText), ["12"], file: file, line: line)
    }

    // MARK: a. Every caller of the whole-screen save

    func test_a_reducedToggle_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.setReduced(true, using: w.ctx)
        assertNotLogged(w.bench, set: 1)
        vm.setReduced(false, using: w.ctx)
        assertNotLogged(w.bench, set: 1)
        XCTAssertFalse(w.today.hasLoggedSet)
        XCTAssertEqual(w.today.status, .planned)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_addSet_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: w.ctx)
        XCTAssertEqual(w.bench.targetSets, 4)
        assertNotLogged(w.bench, set: 1)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_pumpRating_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        log(vm, 1, set: 1, w.ctx)
        type(vm, 0, set: 1)
        vm.setPumpRating(exerciseID: vm.exercises[1].id, setIndex: 1, rating: .good, context: w.ctx)
        assertNotLogged(w.bench, set: 1)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_swap_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        let other = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "leg_extension" })
        vm.swapExercise(at: 1, with: other, context: w.ctx)
        vm.persist(using: w.ctx)          // what the swap sheet does next
        assertNotLogged(w.bench, set: 1)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_sessionNote_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "elbow", context: w.ctx)
        assertNotLogged(w.bench, set: 1)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_skip_doesNotLogATypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.skipSet(exerciseID: vm.exercises[1].id, setIndex: 1, context: w.ctx)
        assertNotLogged(w.bench, set: 1)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 1)
    }

    func test_a_logOfOneSet_doesNotLogAnyOtherTypedSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 2)
        type(vm, 1, set: 1, load: "55")
        log(vm, 0, set: 1, w.ctx)
        XCTAssertEqual(w.bench.actualReps[0], 8, "the tapped set")
        assertNotLogged(w.bench, set: 2)
        assertNotLogged(w.curl, set: 1)
        let again = SessionScreenViewModel(session: w.today)
        assertTyped(again, 0, set: 2)
        assertTyped(again, 1, set: 1, load: "55")
    }

    func test_a_finishedSessionSavedAgain_doesNotLogATypedExtraSet() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        for e in 0..<2 { for n in 1...3 { log(vm, e, set: n, w.ctx) } }
        try vm.finish(using: w.ctx)
        type(vm, 0, set: 4)
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "late", context: w.ctx)
        assertNotLogged(w.bench, set: 4)
    }

    // MARK: b. Drafts survive a reload and a restart

    func test_b_typedValues_surviveAReload() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.refreshFromSession()
        assertTyped(vm, 0, set: 1)
    }

    func test_b_typedValues_surviveARestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.store")
        let w = try make(url: url)
        type(SessionScreenViewModel(session: w.today), 0, set: 2)       // no other save: the edits store themselves
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
        keep.append(c)
        let todayID = w.today.id
        let reopened = try XCTUnwrap(ModelContext(c).fetch(FetchDescriptor<Session>()).first { $0.id == todayID })
        assertTyped(SessionScreenViewModel(session: reopened), 0, set: 2)
        XCTAssertFalse(reopened.hasLoggedSet)
    }

    func test_b_onlyWhatWasTyped_isHeld_theRestFollowsThePlan() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        vm.updateActualReps(exerciseID: vm.exercises[0].id, setIndex: 1, text: "9")
        vm.flushDrafts()          // the pause in typing
        w.bench.plannedLoadsBySet = [110, 110, 110]; w.bench.suggestedLoad = 110
        let again = SessionScreenViewModel(session: w.today)
        XCTAssertEqual(again.exercises[0].sets[0].actualRepsText, "9")
        XCTAssertEqual(again.exercises[0].sets[0].actualLoadText, "110.0".replacingOccurrences(of: ".0", with: ""))
    }

    func test_b_anEmptiedLoadField_staysEmpty() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        vm.updateActualLoad(exerciseID: vm.exercises[0].id, setIndex: 1, text: "")
        vm.flushDrafts()          // the pause in typing
        XCTAssertEqual(SessionScreenViewModel(session: w.today).exercises[0].sets[0].actualLoadText, "")
    }

    func test_b_aUnitSwitch_showsTheTypedLoadInTheNewUnit() throws {
        let w = try make()
        let profile = UserProfile()
        w.ctx.insert(profile); try w.ctx.save()
        let vm = SessionScreenViewModel(session: w.today)
        vm.updateActualLoad(exerciseID: vm.exercises[0].id, setIndex: 1, text: "220")
        profile.loadUnit = .kg; try w.ctx.save()
        vm.refreshFromSession()
        XCTAssertEqual(vm.exercises[0].sets[0].actualLoadText, LoadFormatter(unit: .kg).oneDecimal(220))
        XCTAssertEqual(vm.exercises[0].sets[0].actualLoad, 220)
    }

    func test_b_aTypedRowPastTheFourth_isShownAgain() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: w.ctx)     // rows 1-4 were there; the new one is row 5
        type(vm, 0, set: 5)
        assertTyped(SessionScreenViewModel(session: w.today), 0, set: 5)
    }

    func test_b_switchesAnEarlierBuildStoredUnlogged_stayOnScreenAsDrafts() throws {
        let w = try make()
        w.bench.usedRestPauseFlags = [true, false, false]
        w.bench.restPausePatternsBySet = ["9+3", "", ""]
        try w.ctx.save()
        let vm = SessionScreenViewModel(session: w.today)
        vm.persist(using: w.ctx)
        let again = SessionScreenViewModel(session: w.today)
        XCTAssertTrue(again.exercises[0].sets[0].usedRestPause)
        XCTAssertEqual(again.exercises[0].sets[0].restPausePattern, "9+3")
    }

    // MARK: Clearing, and no other reader

    func test_logging_storesTheSetOnce_andClearsItsDraft() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        type(vm, 0, set: 2)
        log(vm, 0, set: 1, w.ctx)
        XCTAssertEqual(w.bench.actualReps.filter { $0 > 0 }, [9])
        XCTAssertEqual(w.bench.actualLoads[0], 142.5)
        XCTAssertEqual(RIREntry.recorded(w.bench, at: 0), 1)
        XCTAssertEqual(Set(SetDraft.decode(w.bench.setDrafts).keys), [2])
    }

    func test_skippingASet_clearsItsDraft() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 1, context: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
    }

    func test_finish_clearsEveryDraft_andCarriesNoneForward() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        for e in 0..<2 { for n in 1...3 { log(vm, e, set: n, w.ctx) } }
        type(vm, 0, set: 4, load: "300")
        XCTAssertNotNil(w.bench.setDrafts)
        try vm.finish(using: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "after", context: w.ctx)
        XCTAssertNil(w.bench.setDrafts, "a later save does not put it back")
        assertNotLogged(w.bench, set: 4)
        let nextBench = try XCTUnwrap(w.next.items.first { $0.order == 1 })
        XCTAssertFalse(nextBench.plannedLoadsBySet.contains(300))
        XCTAssertNotEqual(nextBench.suggestedLoad, 300)
    }

    func test_skippingTheSession_clearsEveryDraft() throws {
        let w = try make()
        type(SessionScreenViewModel(session: w.today), 0, set: 1)
        try SessionItemEditService.skip(w.today, in: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
    }

    func test_todaysSkipSession_clearsEveryDraft() throws {
        let w = try make()
        type(SessionScreenViewModel(session: w.today), 0, set: 1)
        try SessionItemEditService.skipUnlogged(w.today, in: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
    }

    func test_swappingTheExercise_clearsItsDrafts_andKeepsTheOthers() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        type(vm, 1, set: 1)
        let other = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "leg_extension" })
        vm.swapExercise(at: 0, with: other, context: w.ctx)
        vm.persist(using: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
        XCTAssertNotNil(w.curl.setDrafts)
        XCTAssertFalse(vm.exercises[0].sets[0].usedRestPause)
    }

    func test_typing_leavesEverythingElseOnTheItemAsItWas() throws {
        let w = try make()
        let before = w.bench.writeFingerprint()
        let stamp = w.bench.updatedAt
        type(SessionScreenViewModel(session: w.today), 0, set: 1)
        XCTAssertEqual(w.bench.writeFingerprint(), before)
        XCTAssertEqual(w.bench.updatedAt, stamp)
        XCTAssertNil(w.today.startedAt)
    }

    func test_replacingTheExercise_inTheProgram_clearsItsDraft() throws {
        let w = try make()
        let meso = MesoBlock(name: "Block", startDate: day(0), status: .active)
        w.ctx.insert(meso)
        w.today.meso = meso; w.next.meso = meso
        try w.ctx.save()
        type(SessionScreenViewModel(session: w.today), 0, set: 1)
        let plan = SessionItemEditService.planReplace(meso: meso, dayLabel: "Upper A", from: "bench_press", to: "machine_chest_press",
                                                      scope: .allRemaining, context: w.ctx, now: day(0))
        XCTAssertFalse(plan.targets.isEmpty)
        try SessionItemEditService.apply(plan, in: w.ctx)
        XCTAssertNil(w.bench.setDrafts)
    }

    func test_aScheduledBlockTakingOver_clearsTheDraftsOfTheSessionsItSkips() throws {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        var friday = Calendar.current.startOfDay(for: day(1))          // this program starts on a Friday
        while Calendar.current.component(.weekday, from: friday) != 6 { friday = Calendar.current.date(byAdding: .day, value: 1, to: friday)! }
        let start = Calendar.current.date(byAdding: .day, value: 14, to: friday)!
        try PreparedProgramSeeder.apply(startDate: friday, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx)
        let active = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let first = try XCTUnwrap(active.sessions.sorted { $0.date < $1.date }.first)
        let item = try XCTUnwrap(first.items.first)
        item.setDrafts = SetDraft.encode([1: SetDraft(repsText: "9", reps: 9)])
        try ctx.save()
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: start).outcome, .activated)
        XCTAssertNotNil(first.skippedAt)
        XCTAssertNil(item.setDrafts)
        ScheduledBlockService.dismissNotice()
    }

    func test_backupExport_holdsNoDraft() throws {
        let w = try make()
        type(SessionScreenViewModel(session: w.today), 0, set: 1, load: "142.25")
        let export = try BackupTestSupport.exportJSON(w.ctx)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: export), as: UTF8.self)
        XCTAssertFalse(text.contains("setDrafts"))
        XCTAssertFalse(text.contains("142.25"))
        XCTAssertFalse(text.contains("9+3"))
    }

    func test_aFieldWritingBackWhatItShows_recordsNoDraft() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        let id = vm.exercises[0].id, row = vm.exercises[0].sets[0]
        vm.updateActualLoad(exerciseID: id, setIndex: 1, text: row.actualLoadText)
        vm.updateActualReps(exerciseID: id, setIndex: 1, text: row.actualRepsText)
        XCTAssertNil(w.bench.setDrafts)
    }

    // MARK: A new set count or new set roles

    /// Both lifts of today's session with something typed on set 1, in one block with next week's session.
    private func typedInABlock() throws -> (World, MesoBlock) {
        let w = try make()
        let meso = MesoBlock(name: "Block", startDate: day(0), status: .active)
        w.ctx.insert(meso)
        w.today.meso = meso; w.next.meso = meso
        try w.ctx.save()
        for s in [w.today, w.next] {
            let vm = SessionScreenViewModel(session: s)
            type(vm, 0, set: 1); type(vm, 1, set: 1)
        }
        XCTAssertNotNil(w.bench.setDrafts)
        return (w, meso)
    }

    private func items(_ w: World, _ s: Session) -> (bench: SessionItem, curl: SessionItem) {
        (s.items.first { $0.order == 1 }!, s.items.first { $0.order == 2 }!)
    }

    func test_layout_theProgramTabSetStepper_clearsOnlyThatLiftsDrafts() throws {
        let (w, _) = try typedInABlock()
        PlanStepperEdits.setSets(w.bench, to: 3)          // the count it has
        XCTAssertNotNil(w.bench.setDrafts, "no change, nothing cleared")
        PlanStepperEdits.setSets(w.bench, to: 4)
        XCTAssertNil(w.bench.setDrafts)
        XCTAssertNotNil(w.curl.setDrafts)
    }

    func test_layout_aCountChangeOnALiftWithATopSet_clearsItsDrafts() throws {
        let (w, _) = try typedInABlock()
        w.bench.plannedLoadsBySet = [100, 100, 100, 120]
        w.bench.plannedRepsBySet = [8, 8, 8, 4]; w.bench.plannedRIRsBySet = [2, 2, 2, 1]
        w.bench.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        PlanStepperEdits.setSets(w.bench, to: 2)          // the top row moves from set 4 to set 3
        XCTAssertNil(w.bench.setDrafts)
    }

    func test_layout_aNewTopSet_andRemovingIt_clearDrafts_withTheSameCount() throws {
        let (w, _) = try typedInABlock()
        let drafts = w.bench.setDrafts
        w.bench.setRoles(SessionItem.roles(backOffs: 3, tops: 1))
        XCTAssertNil(w.bench.setDrafts, "a top set added")
        w.bench.setDrafts = drafts
        w.bench.setRoles(SessionItem.roles(backOffs: 3, tops: 1))
        XCTAssertNotNil(w.bench.setDrafts, "the same roles")
        w.bench.setRoles(nil)
        XCTAssertNil(w.bench.setDrafts, "the top set removed")
    }

    func test_layout_changePrescription_addingATopSet_clearsDrafts_andItsUndoClearsAgain() throws {
        let (w, meso) = try typedInABlock()
        let change = PrescriptionChange(topSet: .set(TopSetSpec(count: 1, repMin: 4, repMax: 4, rir: 1)))
        let plan = SessionItemEditService.planChangePrescription(meso: meso, dayLabel: "Upper A", exerciseId: "bench_press",
                                                                 change: change, now: day(0))
        let undo = SessionItemEditService.capturePrescriptionUndo(for: plan)
        _ = try SessionItemEditService.applyChange(plan, in: w.ctx)
        for s in [w.today, w.next] {
            XCTAssertNil(items(w, s).bench.setDrafts)
            XCTAssertNotNil(items(w, s).curl.setDrafts)
        }
        type(SessionScreenViewModel(session: w.today), 0, set: 1)          // typed on the new layout
        _ = try SessionItemEditService.undoPrescriptionChange(undo, in: w.ctx)
        XCTAssertNil(w.bench.setDrafts, "the top set is gone again")
        XCTAssertNotNil(w.curl.setDrafts)
    }

    func test_layout_aChangePrescriptionThatFailsToSave_keepsTheDrafts() throws {
        let (w, meso) = try typedInABlock()
        let plan = SessionItemEditService.planChangePrescription(meso: meso, dayLabel: "Upper A", exerciseId: "bench_press",
                                                                 change: PrescriptionChange(setDelta: 1), now: day(0))
        let before = w.bench.setDrafts
        var hooks = SessionItemEditService.ApplyHooks(); hooks.forceSaveFailure = true
        XCTAssertThrowsError(try SessionItemEditService.applyChange(plan, in: w.ctx, hooks: hooks))
        XCTAssertEqual(w.bench.targetSets, 3)
        XCTAssertEqual(w.bench.setDrafts, before)
    }

    func test_layout_applyingAPlanForward_clearsDraftsWhereTheCountChanges() throws {
        let (w, _) = try typedInABlock()
        PlanStepperEdits.setSets(w.bench, to: 4)
        w.bench.planEdited = false
        _ = ProgramPlanPropagationService.applyToBlock(from: w.today, in: w.ctx)
        let later = items(w, w.next)
        XCTAssertEqual(later.bench.targetSets, 4)
        XCTAssertNil(later.bench.setDrafts)
        XCTAssertNotNil(later.curl.setDrafts)
    }

    func test_layout_addSetOnTheSessionScreen_keepsATopSetsDraftOnTheTopRow() throws {
        let w = try make()
        w.bench.plannedLoadsBySet = [100, 100, 100, 120]
        w.bench.plannedRepsBySet = [8, 8, 8, 4]; w.bench.plannedRIRsBySet = [2, 2, 2, 1]
        w.bench.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        try w.ctx.save()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 4)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: w.ctx)
        let reloaded = SessionScreenViewModel(session: w.today)
        XCTAssertEqual(reloaded.exercises[0].sets.first(where: \.isTop)?.index, 5)
        assertTyped(reloaded, 0, set: 5)
    }

    // MARK: Both schedule styles

    /// Flexible moves a session to today on its first LOGGED set. A typed set, saved by another control, neither moves it nor counts as
    /// that first set; Fixed never moves it.
    func test_flexibleAndFixed_typingDoesNotStartTheSession_loggingDoes() throws {
        for style in [ScheduleStyle.fixed, .flexible] {
            let w = try make()
            let meso = MesoBlock(name: "Block", startDate: day(0), status: .active)
            meso.scheduleStyle = style.rawValue
            w.ctx.insert(meso)
            w.today.meso = meso; w.next.meso = meso
            w.today.date = day(2); w.next.date = day(9)
            w.today.programIndex = 1; w.next.programIndex = 2
            try w.ctx.save()
            let planned = w.today.date

            let vm = SessionScreenViewModel(session: w.today)
            type(vm, 0, set: 1)
            vm.setReduced(true, using: w.ctx)
            vm.setReduced(false, using: w.ctx)
            XCTAssertEqual(w.today.date, planned, "\(style): typing moves nothing")
            XCTAssertNil(w.today.startedAt, "\(style)")
            XCTAssertFalse(w.today.hasLoggedSet, "\(style)")

            log(vm, 0, set: 1, w.ctx)
            XCTAssertEqual(Calendar.current.isDateInToday(w.today.date), style == .flexible, "\(style): the first logged set")
            XCTAssertEqual(w.bench.actualReps.first, 9, "\(style)")
            XCTAssertNil(SetDraft.decode(w.bench.setDrafts)[1], "\(style)")
        }
    }

    // MARK: c. A note being typed

    func test_c_aNoteStillBeingTyped_isStoredWhenTheAppLeaves() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 1)
        vm.noteTyped(exerciseID: vm.exercises[1].id, text: "Knee felt off")
        XCTAssertNil(w.curl.sessionNote, "not stored while typing")
        vm.commitTypedNotes(context: w.ctx)
        XCTAssertEqual(w.curl.sessionNote, "Knee felt off")
        assertNotLogged(w.bench, set: 1)
    }

    // MARK: Storing after a pause

    private func waitPastThePause() async throws { try await Task.sleep(nanoseconds: 1_300_000_000) }

    /// Saves of this container's context, counted from now on.
    private func countSaves(_ body: () async throws -> Void) async rethrows -> Int {
        let saves = SaveCount()
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { _ in saves.n += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await body()
        return saves.n
    }

    func test_pause_typingSavesNothingUntilItPauses_thenOnce() async throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        let id = vm.exercises[0].id
        let saves = try await countSaves {
            for text in ["1", "14", "142", "142.", "142.5"] { vm.updateActualLoad(exerciseID: id, setIndex: 1, text: text) }
            XCTAssertNil(w.bench.setDrafts, "nothing while typing")
            try await waitPastThePause()
        }
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[1]?.loadText, "142.5")
    }

    func test_pause_addSetStoresAtOnce() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        vm.updateActualReps(exerciseID: vm.exercises[0].id, setIndex: 1, text: "9")
        vm.addSet(toExerciseID: vm.exercises[1].id, context: w.ctx)
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[1]?.repsText, "9")
    }

    func test_pause_logOfAnotherSetStoresAtOnce_andARefusedLogToo() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        let id = vm.exercises[0].id
        vm.updateActualReps(exerciseID: id, setIndex: 2, text: "9")
        log(vm, 0, set: 1, w.ctx)
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[2]?.repsText, "9")

        vm.updateActualReps(exerciseID: id, setIndex: 2, text: "")
        vm.updateActualLoad(exerciseID: id, setIndex: 2, text: "120")
        vm.handleSetLogged(exerciseID: id, setIndex: 2, context: w.ctx)
        XCTAssertEqual(vm.logRefusal, LogRefusalText.noReps)
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[2]?.loadText, "120")
    }

    func test_pause_leavingTheForegroundStoresAtOnce() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        type(vm, 0, set: 2)
        vm.updateActualLoad(exerciseID: vm.exercises[0].id, setIndex: 2, text: "150")
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[2]?.loadText, "142.5", "still the value before the last keystroke")
        vm.leaveForeground(context: w.ctx)
        XCTAssertEqual(SetDraft.decode(w.bench.setDrafts)[2]?.loadText, "150")
        assertNotLogged(w.bench, set: 2)
    }

    func test_pause_aReloadInsideThePauseKeepsWhatWasTyped() throws {
        let w = try make()
        let vm = SessionScreenViewModel(session: w.today)
        vm.updateActualLoad(exerciseID: vm.exercises[0].id, setIndex: 2, text: "142.5")
        vm.refreshFromSession()
        XCTAssertEqual(vm.exercises[0].sets[1].actualLoadText, "142.5")
    }
}

// MARK: - Tapping a filled Load or Reps field selects its text

/// The real session screen in a window: the field that takes the keyboard is the one a tap would focus.
@MainActor
final class SelectOnFocusTests: BlockRescheduleTestCase {

    private func screen(_ prepare: (SessionScreenViewModel) -> Void = { _ in }) throws -> UIWindow {
        let ctx = try context()
        let item = SessionItem(order: 1, exerciseId: "barbell_curl", targetReps: 8, targetSets: 2, targetRIR: 2, suggestedLoad: 100, repMin: 6, repMax: 10)
        item.plannedRepsBySet = [8, 8]; item.plannedLoadsBySet = [100, 100]; item.plannedRIRsBySet = [2, 2]
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Arms", items: [item])
        ctx.insert(session); try ctx.save()
        let vm = SessionScreenViewModel(session: session); prepare(vm)
        let window = try show(SessionView(viewModel: vm).modelContext(ctx))
        window.makeKey()
        return window
    }

    private func fields(_ view: UIView) -> [UITextField] {
        ((view as? UITextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
    }

    private func selected(_ f: UITextField) -> String {
        f.selectedTextRange.flatMap { f.text(in: $0) } ?? ""
    }

    private func focus(_ f: UITextField) async throws {
        XCTAssertTrue(f.becomeFirstResponder())
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    func test_loadAndReps_selectTheirTextOnFocus_soTypingReplacesIt_andALaterCursorPlacementStays() async throws {
        let window = try screen()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("the set rows") { self.fields(window).filter { $0.keyboardType == .decimalPad }.count >= 2 }
        let load = try XCTUnwrap(fields(window).first { $0.keyboardType == .decimalPad })
        let reps = try XCTUnwrap(fields(window).first { $0.keyboardType == .numberPad && $0.text?.isEmpty == false })
        for (field, typed) in [(load, "355"), (reps, "6")] {
            let shown = try XCTUnwrap(field.text); XCTAssertFalse(shown.isEmpty, "prefilled")
            try await focus(field)
            XCTAssertEqual(selected(field), shown, "the whole text is selected")

            // A second tap puts the cursor somewhere: it stays there.
            let end = field.endOfDocument
            field.selectedTextRange = field.textRange(from: end, to: end)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(selected(field), "", "not selected again while the field keeps the keyboard")

            // Left and tapped again: selected again, and typing replaces the value.
            field.resignFirstResponder(); try await Task.sleep(nanoseconds: 200_000_000)
            try await focus(field)
            field.insertText(typed); try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(field.text, typed, "typing replaced \(shown)")
            field.resignFirstResponder(); try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func test_aDropSetsFilledFields_selectTheirTextToo() async throws {
        let window = try screen { vm in
            let id = vm.exercises[0].id
            vm.updateDropSetToggle(exerciseID: id, setIndex: 1, isOn: true)
            vm.updateDropSetLoad(exerciseID: id, setIndex: 1, dropIndex: 0, text: "95")
            vm.updateDropSetReps(exerciseID: id, setIndex: 1, dropIndex: 0, text: "12")
        }
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("the drop fields") { self.fields(window).contains { $0.text == "95" } && self.fields(window).contains { $0.text == "12" } }
        for text in ["95", "12"] {
            let field = try XCTUnwrap(fields(window).first { $0.text == text })
            try await focus(field)
            XCTAssertEqual(selected(field), text)
            field.resignFirstResponder(); try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func test_pause_leavingAFieldStoresAtOnce() async throws {
        let window = try screen()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 700_000_000)
        let container = try XCTUnwrap(keep.last)
        /// As the store holds it, read afresh: the screen saves through its own context.
        func stored() throws -> Data? { try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<SessionItem>()).first).setDrafts }
        let field = try XCTUnwrap(fields(window).first { $0.keyboardType == .numberPad })
        try await focus(field)
        field.insertText("7")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(try stored(), "inside the pause")
        field.resignFirstResponder()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(try stored())
    }
}

// MARK: - What is typed first replaces what the field held

final class FreshFocusTests: XCTestCase {

    private func after(_ held: String, _ text: String, tappedAgain: Bool = false) -> String {
        var f = FreshFocus()
        f.focused(holding: held)
        if tappedAgain { f.end() }
        return f.edited(to: text) ?? text
    }

    func test_charactersAddedToTheOldValue_leaveOnlyThemselves() {
        XCTAssertEqual(after("2", "21"), "1")
        XCTAssertEqual(after("350", "3505"), "5")
        XCTAssertEqual(after("2", "22"), "2")
    }

    func test_theCursorsPositionDoesNotMatter() {
        XCTAssertEqual(after("35", "235"), "2", "at the start")
        XCTAssertEqual(after("35", "325"), "2", "in the middle")
        XCTAssertEqual(after("35", "352"), "2", "at the end")
        XCTAssertEqual(after("35", "12035"), "120", "a run of several")
        XCTAssertEqual(after("12", "1212"), "12", "readable two ways: the run at the end")
    }

    func test_afterASecondTap_theCursorInsertsAsUsual() {
        XCTAssertEqual(after("35", "235", tappedAgain: true), "235")
        XCTAssertEqual(after("35", "325", tappedAgain: true), "325")
    }

    func test_afterASecondTap_theCharactersAreAdded() {
        XCTAssertEqual(after("350", "3505", tappedAgain: true), "3505")
    }

    func test_aDeletion_anEmptyField_andAPasteOfSomethingElse_areLeftAlone() {
        XCTAssertEqual(after("350", "35"), "35")
        XCTAssertEqual(after("", "5"), "5")
        XCTAssertEqual(after("", "25"), "25")
        XCTAssertEqual(after("350", "4005"), "4005")
        XCTAssertEqual(after("35", "4125"), "4125", "not one run put into the old value")
    }

    func test_onlyTheFirstEditCounts_evenOneThatReadsTheSame() {
        var f = FreshFocus()
        f.focused(holding: "1")
        XCTAssertNil(f.edited(to: "1"), "the selected 1 replaced by a typed 1")
        XCTAssertNil(f.edited(to: "12"), "then a 2: part of the new number")
        XCTAssertFalse(f.isFresh)
    }
}

// MARK: - Every other numeric field selects its text too

/// The real screens in a window, each numeric field focused as a tap focuses it: the whole value is selected, so the next keystroke
/// replaces it.
@MainActor
final class SelectOnFocusScreensTests: BlockRescheduleTestCase {

    private func fields(_ view: UIView) -> [UITextField] {
        ((view as? UITextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
    }

    private func numeric(_ window: UIWindow) -> [UITextField] {
        fields(window).filter { $0.keyboardType == .decimalPad || $0.keyboardType == .numberPad }
    }

    /// Focuses the field showing each of `shown` and checks the selection; then types over the first one.
    private func check(_ window: UIWindow, shows shown: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        window.makeKey()
        try await until("fields showing \(shown)") { shown.allSatisfy { text in self.numeric(window).contains { $0.text == text } } }
        try await Task.sleep(nanoseconds: 500_000_000)
        for text in shown {
            let field = try XCTUnwrap(numeric(window).first { $0.text == text }, "no field shows \(text)", file: file, line: line)
            XCTAssertTrue(field.becomeFirstResponder(), text, file: file, line: line)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(field.selectedTextRange.flatMap { field.text(in: $0) } ?? "", text, "all of it is selected", file: file, line: line)

            // A cursor placed afterwards stays where it was put.
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(field.selectedTextRange?.isEmpty, true, text, file: file, line: line)
            field.resignFirstResponder()
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private func close(_ window: UIWindow) { window.isHidden = true; window.rootViewController = nil }

    private func item(_ ctx: ModelContext) throws -> (Session, SessionItem) {
        let item = SessionItem(order: 1, exerciseId: "barbell_curl", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 115, repMin: 6, repMax: 10)
        item.plannedRepsBySet = [9]; item.plannedLoadsBySet = [115]; item.plannedRIRsBySet = [3]
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Arms", items: [item])
        ctx.insert(session); try ctx.save()
        return (session, item)
    }

    /// The keystroke that beats the selection: the cursor still at the end of the old value, nothing selected.
    private func typeAhead(_ window: UIWindow, _ old: String, _ typed: [String], reads: String, atStart: Bool = false,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        window.makeKey()
        try await until("a field showing \(old)") { self.numeric(window).contains { $0.text == old } }
        try await Task.sleep(nanoseconds: 500_000_000)
        let field = try XCTUnwrap(numeric(window).first { $0.text == old }, file: file, line: line)
        XCTAssertTrue(field.becomeFirstResponder(), file: file, line: line)
        let cursor = atStart ? field.beginningOfDocument : field.endOfDocument
        field.selectedTextRange = field.textRange(from: cursor, to: cursor)
        for key in typed { field.insertText(key) }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(field.text, reads, "typed \(typed) over \(old)", file: file, line: line)
        field.resignFirstResponder()
        try await Task.sleep(nanoseconds: 400_000_000)
    }

    func test_aDigitThatBeatsTheSelection_replacesTheValue_onTheProgramTab() async throws {
        EffortTracking.mode = .detailed
        let ctx = try context()
        let (session, item) = try item(ctx)
        let window = try show(NavigationStack { ProgramDayDetailView(session: session) }.modelContext(ctx))
        defer { close(window) }
        try await typeAhead(window, "115", ["1", "2", "0"], reads: "120")
        try await typeAhead(window, "9", ["1", "0"], reads: "10")
        try await typeAhead(window, "3", ["1"], reads: "1")
        XCTAssertEqual(item.plannedLoadsBySet.first, 120)
        XCTAssertEqual(item.plannedRepsBySet.first, 10)
        XCTAssertEqual(item.plannedRIRsBySet.first, 1)
    }

    func test_aCursorLeftAtTheStart_stillReplaces_onBothScreens() async throws {
        EffortTracking.mode = .detailed
        let ctx = try context()
        let (session, item) = try item(ctx)
        let plan = try show(NavigationStack { ProgramDayDetailView(session: session) }.modelContext(ctx))
        try await typeAhead(plan, "115", ["2"], reads: "2", atStart: true)
        XCTAssertEqual(item.plannedLoadsBySet.first, 2)
        close(plan)

        let (other, _) = try self.item(ctx)
        let vm = SessionScreenViewModel(session: other)
        let logging = try show(SessionView(viewModel: vm).modelContext(ctx))
        defer { close(logging) }
        try await typeAhead(logging, "115", ["2"], reads: "2", atStart: true)
        XCTAssertEqual(vm.exercises[0].sets[0].actualLoadText, "2")
    }

    func test_aDigitThatBeatsTheSelection_replacesTheValue_onTheSessionScreen() async throws {
        EffortTracking.mode = .detailed
        let ctx = try context()
        let (session, _) = try item(ctx)
        let vm = SessionScreenViewModel(session: session)
        let window = try show(SessionView(viewModel: vm).modelContext(ctx))
        defer { close(window) }
        try await typeAhead(window, "115", ["9", "5"], reads: "95")
        XCTAssertEqual(vm.exercises[0].sets[0].actualLoadText, "95")
        let reps = vm.exercises[0].sets[0].actualRepsText
        try await typeAhead(window, reps, ["7"], reads: "7")
        XCTAssertEqual(vm.exercises[0].sets[0].actualRepsText, "7")
    }

    func test_theProgramTabsPerSetPlan_loadRepsAndRIR() async throws {
        EffortTracking.mode = .detailed
        let ctx = try context()
        let (session, _) = try item(ctx)
        let window = try show(NavigationStack { ProgramDayDetailView(session: session) }.modelContext(ctx))
        defer { close(window) }
        try await check(window, shows: ["115", "9", "3"])
    }

    func test_theSessionScreensRIRField() async throws {
        EffortTracking.mode = .detailed
        let ctx = try context()
        let (session, _) = try item(ctx)
        let vm = SessionScreenViewModel(session: session)
        vm.updateActualRIR(exerciseID: vm.exercises[0].id, setIndex: 1, text: "4")
        let window = try show(SessionView(viewModel: vm).modelContext(ctx))
        defer { close(window) }
        try await check(window, shows: ["4"])
    }

    func test_settings_theDefaultLoadStepAndBodyWeight() async throws {
        let ctx = try context()
        let profile = UserProfile()
        profile.minLoadIncrement = 7.5; profile.bodyWeight = 183
        ctx.insert(profile); try ctx.save()
        let window = try show(SettingsView().modelContext(ctx))
        defer { close(window) }
        try await check(window, shows: ["7.5", "183"])
    }

    func test_theExerciseNoteSheet_maxLoadLoadStepAndBaseWeight() async throws {
        let ctx = try context()
        let profile = UserProfile()
        profile.setMaxLoad(245, exerciseId: "barbell_curl")
        profile.setLoadStep(2.5, exerciseId: "barbell_curl")
        profile.setLoadBase(31, exerciseId: "barbell_curl")
        ctx.insert(profile); try ctx.save()
        let window = try show(ExerciseNoteSheet(exerciseId: "barbell_curl", exerciseName: "Barbell Curl", onClose: {}).modelContext(ctx))
        defer { close(window) }
        try await check(window, shows: ["245", "2.5", "31"])
    }
}

// MARK: - Typing, then at once something else

/// What is typed and then followed at once by an action, inside the pause. No test here waits the pause out or asks for a flush: the
/// pause is a minute long, so what reaches the store got there because of the action.
@MainActor
final class DraftFlushTests: BlockRescheduleTestCase {
    private var pause: TimeInterval = 0
    private var window: UIWindow?

    override func setUp() async throws {
        try await super.setUp()
        pause = SessionScreenViewModel.draftPause
        SessionScreenViewModel.draftPause = 60
    }
    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        SessionScreenViewModel.draftPause = pause
        try await super.tearDown()
    }

    private struct World {
        let ctx: ModelContext
        let session: Session
        let next: Session
        var bench: SessionItem { session.items.first { $0.order == 1 }! }
        var curl: SessionItem { session.items.first { $0.order == 2 }! }
    }

    private func world() throws -> World {
        let ctx = try context()
        func items() -> [SessionItem] {
            [("bench_press", 100.0), ("barbell_curl", 50.0)].enumerated().map { order, lift in
                let i = SessionItem(order: order + 1, exerciseId: lift.0, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: lift.1, repMin: 6, repMax: 10)
                i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [lift.1, lift.1, lift.1]; i.plannedRIRsBySet = [2, 2, 2]
                return i
            }
        }
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Upper A", items: items())
        let next = Session(date: Calendar.current.date(byAdding: .day, value: 7, to: Date())!, status: .planned, weekIndex: 2, dayLabel: "Upper A", items: items())
        ctx.insert(session); ctx.insert(next)
        try ctx.save()
        return World(ctx: ctx, session: session, next: next)
    }

    /// Load, reps and RIR into one row, as the fields write them.
    private func type(_ vm: SessionScreenViewModel, _ e: Int, set n: Int, load: String = "142.5", reps: String = "9") {
        let id = vm.exercises[e].id
        vm.updateActualLoad(exerciseID: id, setIndex: n, text: load)
        vm.updateActualReps(exerciseID: id, setIndex: n, text: reps)
        vm.updateActualRIR(exerciseID: id, setIndex: n, text: "1")
    }

    /// The row's draft as the store holds it.
    private func draft(_ item: SessionItem, _ n: Int) -> SetDraft? { SetDraft.decode(item.setDrafts)[n] }

    private func assertKept(_ item: SessionItem, set n: Int, load: String = "142.5", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(draft(item, n)?.loadText, load, "stored load", file: file, line: line)
        XCTAssertEqual(draft(item, n)?.repsText, "9", "stored reps", file: file, line: line)
        assertNotLogged(item, set: n, file: file, line: line)
    }

    private func assertNotLogged(_ item: SessionItem, set n: Int, file: StaticString = #filePath, line: UInt = #line) {
        let i = n - 1
        XCTAssertEqual(i < item.actualReps.count ? item.actualReps[i] : 0, 0, "not logged: reps", file: file, line: line)
        XCTAssertEqual(i < item.actualLoads.count ? item.actualLoads[i] : 0, 0, "not logged: load", file: file, line: line)
        XCTAssertNil(RIREntry.recorded(item, at: i), "not logged: RIR", file: file, line: line)
    }

    private func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func host(_ view: some View) throws {
        let w = try show(view)
        w.makeKey()
        window = w
    }

    func test_flush_a_backgrounding() async throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        let phase = PhaseSwitch()
        try host(PhasedSession(phase: phase, vm: vm).modelContext(w.ctx))
        try await wait(1)                        // the screen has appeared and read itself
        type(vm, 0, set: 2)
        XCTAssertNil(w.bench.setDrafts, "inside the pause")
        phase.value = .background
        try await until("the draft") { w.bench.setDrafts != nil }
        assertKept(w.bench, set: 2)
    }

    func test_flush_b_leavingTheField() async throws {
        let w = try world()
        try host(SessionView(viewModel: SessionScreenViewModel(session: w.session)).modelContext(w.ctx))
        func fields(_ v: UIView) -> [UITextField] { ((v as? UITextField).map { [$0] } ?? []) + v.subviews.flatMap(fields) }
        try await until("the set rows") { fields(self.window!).contains { $0.keyboardType == .decimalPad } }
        try await wait(0.7)
        let field = try XCTUnwrap(fields(window!).first { $0.keyboardType == .decimalPad })
        XCTAssertTrue(field.becomeFirstResponder())
        try await wait(0.3)                      // the field selects its text
        field.insertText("142.5")
        try await wait(0.1)
        XCTAssertNil(w.bench.setDrafts, "inside the pause")
        field.resignFirstResponder()
        try await until("the draft") { w.bench.setDrafts != nil }
        XCTAssertEqual(draft(w.bench, 1)?.loadText, "142.5")
        assertNotLogged(w.bench, set: 1)
    }

    func test_flush_c_log() throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        type(vm, 0, set: 1)
        type(vm, 0, set: 2, load: "150")
        let id = vm.exercises[0].id
        XCTAssertNil(vm.startQuestion(exerciseID: id, setIndex: 1, context: w.ctx))       // the Log button asks this first
        vm.handleSetLogged(exerciseID: id, setIndex: 1, context: w.ctx)
        XCTAssertEqual(w.bench.actualReps.first, 9)
        XCTAssertEqual(w.bench.actualLoads.first, 142.5)
        XCTAssertNil(draft(w.bench, 1))
        assertKept(w.bench, set: 2, load: "150")
    }

    func test_flush_d_addSet() throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        type(vm, 0, set: 2)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: w.ctx)
        XCTAssertEqual(vm.exercises[0].targetSets, 4)
        assertKept(w.bench, set: 2)
        XCTAssertNil(draft(w.bench, 4), "the new row is empty")
    }

    func test_flush_e_navigatingBack() async throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        let nav = PathSwitch()
        try host(PushedSession(nav: nav, vm: vm).modelContext(w.ctx))
        try await wait(0.7)
        nav.path = [1]
        try await wait(1.2)
        type(vm, 0, set: 2)
        XCTAssertNil(w.bench.setDrafts, "inside the pause")
        nav.path = []
        try await until("the draft") { w.bench.setDrafts != nil }
        assertKept(w.bench, set: 2)
    }

    /// Finish needs every planned row logged or skipped, so what can still be typed is the extra row: dropped, as before, never logged,
    /// never carried forward, and no pause that ends later writes it back.
    func test_flush_f_finish() async throws {
        SessionScreenViewModel.draftPause = 0.3
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        for e in 0..<2 { for n in 1...3 { vm.handleSetLogged(exerciseID: vm.exercises[e].id, setIndex: n, context: w.ctx) } }
        type(vm, 0, set: 4, load: "300")
        try vm.finish(using: w.ctx)
        XCTAssertEqual(w.session.status, .completed)
        XCTAssertNil(w.bench.setDrafts)
        try await wait(0.8)
        XCTAssertNil(w.bench.setDrafts, "nothing written back")
        assertNotLogged(w.bench, set: 4)
        XCTAssertEqual(w.bench.actualReps.filter { $0 > 0 }.count, 3)
        let nextBench = try XCTUnwrap(w.next.items.first { $0.order == 1 })
        XCTAssertFalse(nextBench.plannedLoadsBySet.contains(300))
        XCTAssertNotEqual(nextBench.suggestedLoad, 300)
    }

    func test_flush_g_skip() throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        type(vm, 0, set: 1)
        type(vm, 0, set: 2, load: "150")
        vm.skipSet(exerciseID: vm.exercises[0].id, setIndex: 1, context: w.ctx)
        XCTAssertNil(draft(w.bench, 1), "a skipped set holds no draft, as before")
        assertNotLogged(w.bench, set: 1)
        assertKept(w.bench, set: 2, load: "150")
    }

    func test_flush_h_swap() throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        type(vm, 0, set: 2)
        type(vm, 1, set: 2, load: "55")
        let other = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "incline_db_curl" } ?? ExerciseCatalog.all.first { $0.id != "barbell_curl" && $0.id != "bench_press" })
        vm.swapExercise(at: 1, with: other, context: w.ctx)
        vm.persist(using: w.ctx)                 // as the screen's swap does
        XCTAssertNil(w.curl.setDrafts, "the old lift's typing goes with it, as before")
        assertNotLogged(w.curl, set: 2)
        assertKept(w.bench, set: 2)
    }

    func test_flush_i_reducedToggle() throws {
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        type(vm, 0, set: 2)
        vm.setReduced(true, using: w.ctx)
        XCTAssertEqual(w.session.isReduced, true)
        assertKept(w.bench, set: 2)
    }
}

private final class PhaseSwitch: ObservableObject { @Published var value: ScenePhase = .active }
private struct PhasedSession: View {
    @ObservedObject var phase: PhaseSwitch
    let vm: SessionScreenViewModel
    var body: some View { SessionView(viewModel: vm).environment(\.scenePhase, phase.value) }
}
private final class PathSwitch: ObservableObject { @Published var path: [Int] = [] }
private struct PushedSession: View {
    @ObservedObject var nav: PathSwitch
    let vm: SessionScreenViewModel
    var body: some View {
        NavigationStack(path: $nav.path) { Color.clear.navigationDestination(for: Int.self) { _ in SessionView(viewModel: vm) } }
    }
}

private final class SaveCount { var n = 0 }

// MARK: - The session note is saved like a typed set

private final class NoteSessionPath: ObservableObject { @Published var path: [Int] = [] }

private struct NotePushedSession: View {
    @ObservedObject var nav: NoteSessionPath
    let vm: SessionScreenViewModel
    var body: some View {
        NavigationStack(path: $nav.path) {
            Text("Today").navigationDestination(for: Int.self) { _ in SessionView(viewModel: vm) }
        }
    }
}

extension DraftFlushTests {
    /// The note as saved, read by a context of its own.
    private func stored(_ w: World, _ id: UUID?) throws -> String? {
        try ModelContext(w.ctx.container).fetch(FetchDescriptor<SessionItem>()).first { $0.id == id }?.sessionNote
    }

    private func typed(_ w: World, _ text: String = "sore knee") -> SessionScreenViewModel {
        let vm = SessionScreenViewModel(session: w.session)
        vm.noteTyped(exerciseID: vm.exercises[0].id, text: text)
        return vm
    }

    func test_note_isSavedAfterTheTypingPause() async throws {
        SessionScreenViewModel.draftPause = 0.3
        let w = try world()
        _ = typed(w)
        XCTAssertNil(try stored(w, w.bench.id), "not on the keystroke")
        try await wait(0.8)
        XCTAssertEqual(try stored(w, w.bench.id), "sore knee")
    }

    func test_note_isSavedWhenLogIsTapped() throws {
        let w = try world()
        let vm = typed(w)
        _ = vm.startQuestion(exerciseID: vm.exercises[1].id, setIndex: 1, context: w.ctx)
        XCTAssertEqual(try stored(w, w.bench.id), "sore knee")
    }

    func test_note_isSavedBeforeTheScreenIsReadBack() throws {
        let w = try world()
        let vm = typed(w)
        vm.refreshFromSession()
        XCTAssertEqual(try stored(w, w.bench.id), "sore knee")
        XCTAssertEqual(vm.exercises[0].sessionNote, "sore knee")
    }

    func test_note_isSavedWhenASetIsAdded() throws {
        let w = try world()
        let vm = typed(w)
        vm.addSet(toExerciseID: vm.exercises[1].id, context: w.ctx)
        XCTAssertEqual(try stored(w, w.bench.id), "sore knee")
    }

    /// The screen's rows still hold the note as it was before typing: another save must not put that back.
    func test_note_savedByThePause_isNotOverwrittenByALaterSave() async throws {
        SessionScreenViewModel.draftPause = 0.3
        let w = try world()
        let vm = typed(w)
        try await wait(0.8)
        vm.setPumpRating(exerciseID: vm.exercises[1].id, setIndex: 1, rating: .none, context: w.ctx)
        XCTAssertEqual(try stored(w, w.bench.id), "sore knee")
    }

    /// Other screens are not told while the field is being typed in, and are told once it is left.
    func test_note_savedByThePause_isAnnouncedWhenTheFieldIsLeft() async throws {
        SessionScreenViewModel.draftPause = 0.3
        let w = try world()
        let vm = SessionScreenViewModel(session: w.session)
        vm.persist(using: w.ctx)          // settled: a later save has only the note to tell of
        try await wait(0.2)
        let before = DataChanges.shared.generation(of: w.ctx.container)
        vm.noteTyped(exerciseID: vm.exercises[0].id, text: "sore knee")
        try await wait(0.8)
        XCTAssertEqual(DataChanges.shared.generation(of: w.ctx.container), before, "quiet while typing")
        vm.setSessionNote(exerciseID: vm.exercises[0].id, text: "sore knee", context: w.ctx)
        XCTAssertGreaterThan(DataChanges.shared.generation(of: w.ctx.container), before)
    }

    func test_note_isSavedWhenTheSessionIsLeft() async throws {
        let w = try world()
        w.bench.sessionNote = "a"
        try w.ctx.save()
        let vm = SessionScreenViewModel(session: w.session)
        let nav = NoteSessionPath()
        window = try show(NotePushedSession(nav: nav, vm: vm).modelContext(w.ctx))
        nav.path = [1]
        try await wait(1)
        func views(_ v: UIView) -> [UIView] { [v] + v.subviews.flatMap(views) }
        let note = try XCTUnwrap(views(window!).compactMap { $0 as? UITextView }.first, "the first card's note")
        XCTAssertTrue(note.becomeFirstResponder())
        try await wait(0.5)
        note.selectedRange = NSRange(location: note.text.count, length: 0)
        note.insertText("bc")
        try await wait(0.5)
        nav.path = []
        try await wait(1.5)
        XCTAssertEqual(try stored(w, w.bench.id), "abc")
    }
}
