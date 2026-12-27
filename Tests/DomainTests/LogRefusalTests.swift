import SwiftData
import XCTest
@testable import ElitePerformance

/// Log never does nothing silently, and a custom lift's "bodyweight" is read from the saved exercise, not from the UserDefaults copy.
@MainActor
final class LogRefusalTests: XCTestCase {
    private var keep: [ModelContainer] = []

    /// One planned exercise with no planned load.
    private func open(_ exerciseId: String, custom: CustomExercise? = nil) throws -> (ModelContext, SessionItem, SessionScreenViewModel, UISessionExercise) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        if let custom { ctx.insert(custom) }
        let item = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Lower A", items: [item])
        ctx.insert(session)
        try ctx.save()
        let vm = SessionScreenViewModel(session: session)
        return (ctx, item, vm, try XCTUnwrap(vm.exercises.first))
    }

    /// The record says bodyweight and the UserDefaults copy has never heard of the lift (the card shows "BW", with no Load box).
    func test_customBodyweightLift_missingFromTheCachedList_stillLogs() throws {
        let id = "custom_" + UUID().uuidString.lowercased()
        let record = CustomExercise(id: id, name: "Copenhagen test", primaryMuscleRaw: MuscleGroup.core.rawValue, isCompound: false, isBodyweight: true)
        let (ctx, item, vm, ex) = try open(id, custom: record)
        XCTAssertFalse(ExerciseCatalog.all.contains { $0.id == id }, "the cached list does not know it")
        XCTAssertFalse(ex.sets[0].requiresLoadEntry)
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(item.actualReps.first, 8)
        XCTAssertEqual(vm.exercises[0].sets[0].status, SetStatus.completed)
        XCTAssertNil(vm.logRefusal)
    }

    func test_logWithNoLoad_saysWhy_andStoresNothing() throws {
        let (ctx, item, vm, ex) = try open("bench_press")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(vm.logRefusal, LogRefusalText.noLoad)
        XCTAssertNil(item.actualReps.first { $0 > 0 })
        XCTAssertNil(vm.startQuestion(exerciseID: ex.id, setIndex: 1, context: ctx), "no 'start anyway?' in front of a refusal")
        vm.logRefusal = nil
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 1, text: "0")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertNil(vm.logRefusal)
        XCTAssertEqual(item.actualReps.first, 8)
    }

    func test_logWithNoReps_saysWhy_andStoresNothing() throws {
        let (ctx, item, vm, ex) = try open("push_up")
        for text in ["", "0"] {
            vm.logRefusal = nil
            vm.updateActualReps(exerciseID: ex.id, setIndex: 1, text: text)
            vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
            XCTAssertEqual(vm.logRefusal, LogRefusalText.noReps, "reps '\(text)'")
            XCTAssertNil(item.actualReps.first { $0 > 0 })
        }
    }
}

/// A swap that would throw logged sets away asks first, and says how many.
@MainActor
final class SwapConfirmTests: XCTestCase {
    private var keep: [ModelContainer] = []

    func test_swapQuestion_countsTheLoggedSets_andIsSilentWithNone() throws {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let item = SessionItem(order: 1, exerciseId: "push_up", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [item])
        ctx.insert(session)
        try ctx.save()
        let vm = SessionScreenViewModel(session: session)
        let id = vm.exercises[0].id, name = vm.exercises[0].name
        XCTAssertNil(vm.swapQuestion(at: 0))
        vm.handleSetLogged(exerciseID: id, setIndex: 1, context: ctx)
        XCTAssertEqual(vm.swapQuestion(at: 0), "1 logged set of \(name) will be removed.")
        vm.handleSetLogged(exerciseID: id, setIndex: 2, context: ctx)
        XCTAssertEqual(vm.swapQuestion(at: 0), "2 logged sets of \(name) will be removed.")
        XCTAssertNil(vm.swapQuestion(at: 5))
    }
}

/// "Remove exercise?" and the undo line name a custom exercise; its id is never shown.
@MainActor
final class CustomExerciseNameTests: XCTestCase {
    private var keep: [ModelContainer] = []

    func test_aCustomExerciseMissingFromTheCachedList_isNamed_neverShownByItsId() throws {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let id = "custom_40d04047-05de-40eb-b5c5-f6a0f964e140"
        let orphan = "custom_e6db68c8-8bfd-4f6a-9a11-000000000000"
        ctx.insert(CustomExercise(id: id, name: "Tibialis test", primaryMuscleRaw: MuscleGroup.calves.rawValue, isCompound: false))
        let named = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let unknown = SessionItem(order: 2, exerciseId: orphan, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        ctx.insert(Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Lower A", items: [named, unknown]))
        try ctx.save()
        XCTAssertEqual(ExerciseCatalog.name(of: named), "Tibialis test")
        XCTAssertEqual(ExerciseCatalog.name(of: unknown), "Custom exercise")
        XCTAssertEqual(ExerciseCatalog.displayName(for: orphan), "Custom exercise")
    }
}

/// The row Add Set brings onto the card is a planned row like the others: it takes the lift's load, or asks for one.
/// Every assertion is about the row the card shows, not the row `addSet` appends.
@MainActor
final class AddedSetLoadTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private func open(_ exerciseId: String, load: Double) throws -> (ModelContext, Session, SessionItem, SessionScreenViewModel) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let item = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load)
        item.plannedLoadsBySet = [load, load, load]
        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [item])
        ctx.insert(session)
        try ctx.save()
        return (ctx, session, item, SessionScreenViewModel(session: session))
    }

    /// The fourth row the card shows, after Add Set on a three-set lift.
    private func added(_ vm: SessionScreenViewModel) throws -> UISessionSet {
        let ex = vm.exercises[0]
        let shown = ex.sets.filter { ex.isPlannedRow($0) }
        XCTAssertEqual(shown.map(\.index), [1, 2, 3, 4])
        return try XCTUnwrap(shown.last)
    }

    func test_addedSet_onAWeightedLiftWithNoLoad_startsEmpty_andLogAsks_beforeAndAfterReopening() throws {
        let (ctx, session, item, vm) = try open("bench_press", load: 0)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        XCTAssertEqual(try added(vm).actualLoadText, "")
        XCTAssertTrue(try added(vm).requiresLoadEntry)
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 4, context: ctx)
        XCTAssertEqual(vm.logRefusal, LogRefusalText.noLoad)
        XCTAssertNil(item.actualReps.first { $0 > 0 })
        XCTAssertEqual(try added(SessionScreenViewModel(session: session)).actualLoadText, "")
    }

    func test_addedSet_onALiftWithALoad_takesIt_andLogSavesIt_beforeAndAfterReopening() throws {
        let (ctx, session, item, vm) = try open("bench_press", load: 100)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        XCTAssertEqual(try added(vm).plannedLoad, 100)
        XCTAssertEqual(try added(vm).actualLoadText, "100")
        XCTAssertEqual(try added(SessionScreenViewModel(session: session)).actualLoadText, "100")
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 4, context: ctx)
        XCTAssertEqual(item.actualLoads.count > 3 ? item.actualLoads[3] : -1, 100)
    }

    func test_addedSet_onABodyweightLift_isUnchanged() throws {
        let (ctx, _, item, vm) = try open("push_up", load: 0)
        vm.addSet(toExerciseID: vm.exercises[0].id, context: ctx)
        XCTAssertEqual(try added(vm).actualLoadText, "0")
        XCTAssertFalse(try added(vm).requiresLoadEntry)
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 4, context: ctx)
        XCTAssertNil(vm.logRefusal)
        XCTAssertEqual(item.actualReps.count > 3 ? item.actualReps[3] : -1, 8)
    }
}

/// A lift added mid-session takes its load by the same rule as a normal open, from either screen.
@MainActor
final class AddedExerciseLoadTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private enum Path: CaseIterable { case sessionScreen, programTab }

    private struct Added {
        let ctx: ModelContext
        let session: Session
        let item: SessionItem
        let vm: SessionScreenViewModel
        /// The added lift as the card shows it right after the add.
        var exercise: UISessionExercise { vm.exercises.last! }
        var shown: [UISessionSet] { exercise.sets.filter { exercise.isPlannedRow($0) } }
    }

    /// A session to add `exerciseId` to; `history` is the load of a finished session that trained it, `maintenance` the block.
    private func add(_ exerciseId: String, via path: Path, history: Double? = nil, maintenance: Bool = false) throws -> Added {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        if let history {
            let past = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: history)
            past.actualReps = [8, 8, 8]
            past.actualLoads = [history, history, history]
            ctx.insert(Session(date: Date().addingTimeInterval(-7 * 86_400), status: .completed, weekIndex: 1, items: [past]))
        }
        let base = SessionItem(order: 1, exerciseId: "leg_extension", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 50)
        let session = Session(date: Date(), status: .planned, weekIndex: 2, items: [base])
        ctx.insert(session)
        if maintenance {
            let meso = MesoBlock(name: "Maintenance", startDate: Date(), isMaintenance: true)
            ctx.insert(meso)
            session.meso = meso
        }
        try ctx.save()
        let catalog = try XCTUnwrap(ExerciseCatalog.all.first { $0.id == exerciseId })
        let vm: SessionScreenViewModel
        switch path {
        case .sessionScreen:
            vm = SessionScreenViewModel(session: session)
            vm.addExercise(catalog, context: ctx)
        case .programTab:
            ProgramDayDetailView.attachExercise(catalog, to: session, context: ctx)
            try ctx.save()
            vm = SessionScreenViewModel(session: session)
        }
        let item = try XCTUnwrap(session.items.first { $0.exerciseId == exerciseId })
        return Added(ctx: ctx, session: session, item: item, vm: vm)
    }

    private func loads(_ vm: SessionScreenViewModel) -> [String] {
        let ex = vm.exercises.last!
        return ex.sets.filter { ex.isPlannedRow($0) }.map(\.actualLoadText)
    }

    func test_weightedLiftWithNoHistory_startsEmpty_andLogAsks_beforeAndAfterReopening() throws {
        for path in Path.allCases {
            for maintenance in [false, true] {
                let a = try add("bench_press", via: path, maintenance: maintenance)
                let rows = maintenance ? 2 : 3
                XCTAssertEqual(loads(a.vm), Array(repeating: "", count: rows), "\(path) maintenance \(maintenance)")
                XCTAssertEqual(loads(SessionScreenViewModel(session: a.session)), loads(a.vm), "\(path)")
                for set in a.shown {
                    a.vm.logRefusal = nil
                    a.vm.handleSetLogged(exerciseID: a.exercise.id, setIndex: set.index, context: a.ctx)
                    XCTAssertEqual(a.vm.logRefusal, LogRefusalText.noLoad, "\(path) set \(set.index)")
                }
                XCTAssertNil(a.item.actualReps.first { $0 > 0 }, "\(path)")
            }
        }
    }

    func test_weightedLiftWithHistory_showsTheLastLoad_beforeAndAfterReopening() throws {
        for path in Path.allCases {
            for maintenance in [false, true] {
                let a = try add("bench_press", via: path, history: 100, maintenance: maintenance)
                XCTAssertEqual(loads(a.vm), Array(repeating: "100", count: maintenance ? 2 : 3), "\(path) maintenance \(maintenance)")
                XCTAssertEqual(loads(SessionScreenViewModel(session: a.session)), loads(a.vm), "\(path) maintenance \(maintenance)")
                a.vm.handleSetLogged(exerciseID: a.exercise.id, setIndex: 1, context: a.ctx)
                XCTAssertNil(a.vm.logRefusal, "\(path)")
                XCTAssertEqual(a.item.actualLoads.first, 100, "\(path)")
            }
        }
    }

    func test_bodyweightLift_needsNoLoad_beforeAndAfterReopening() throws {
        for path in Path.allCases {
            let a = try add("push_up", via: path)
            XCTAssertFalse(a.shown.contains { $0.requiresLoadEntry }, "\(path)")
            XCTAssertEqual(loads(SessionScreenViewModel(session: a.session)), loads(a.vm), "\(path)")
            a.vm.handleSetLogged(exerciseID: a.exercise.id, setIndex: 1, context: a.ctx)
            XCTAssertNil(a.vm.logRefusal, "\(path)")
            XCTAssertEqual(a.item.actualReps.first, a.shown[0].plannedReps, "\(path)")
        }
    }
}
