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
