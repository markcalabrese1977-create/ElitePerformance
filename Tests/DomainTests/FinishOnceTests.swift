import XCTest
import SwiftData
@testable import ElitePerformance

// MARK: - Volume regulation runs once per finished source (a re-save never moves the target's set count again)

@MainActor
final class VolumeRegulationOnceTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    /// A past session with a pain flag on `exerciseId` (the volume signal: one set fewer), today's session with the lift planned at 3 sets, and next
    /// week's session with it planned at `targetSets`. No block, same day name: the chain is the chronological next occurrence.
    private func make(_ exerciseId: String, load: Double, targetLoad: Double, targetSets: Int) throws -> (ModelContext, Session, SessionItem) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        func item(_ sets: Int, load: Double = load) -> SessionItem {
            let i = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: sets, targetRIR: 2, suggestedLoad: load)
            i.plannedRepsBySet = Array(repeating: 8, count: sets)
            i.plannedLoadsBySet = Array(repeating: load, count: sets)
            i.plannedRIRsBySet = Array(repeating: 2, count: sets)
            return i
        }
        let past = item(3)
        past.actualReps = [8, 8, 0]; past.actualLoads = [load, load, 0]; past.actualRIRs = [2, 2, RIREntry.unset]
        past.restPausePatternsBySet = ["", "", "SKIP"]; past.setFeedbackBySet = ["", "", SetFeedback.pain.rawValue]
        ctx.insert(Session(date: day(-7), status: .completed, weekIndex: 1, dayLabel: "Upper A", items: [past]))
        let today = Session(date: day(0), status: .planned, weekIndex: 2, dayLabel: "Upper A", items: [item(3)])
        ctx.insert(today)
        let target = item(targetSets, load: targetLoad)
        ctx.insert(Session(date: day(7), status: .planned, weekIndex: 3, dayLabel: "Upper A", items: [target]))
        try ctx.save()
        return (ctx, today, target)
    }

    /// Logs every planned set, finishes the way the app does, then edits the exercise note `edits` times. Returns the target's set count after the
    /// finish and after each edit.
    private func setCounts(_ exerciseId: String, load: Double, targetLoad: Double = 0, edits: Int = 4) throws -> [Int] {
        let (ctx, today, target) = try make(exerciseId, load: load, targetLoad: targetLoad, targetSets: 5)
        let vm = SessionScreenViewModel(session: today)
        let id = vm.exercises[0].id
        for n in 1...3 {
            if load > 0 { vm.updateActualLoad(exerciseID: id, setIndex: n, text: "\(Int(load))") }
            vm.updateActualReps(exerciseID: id, setIndex: n, text: "8")
            vm.updateActualRIR(exerciseID: id, setIndex: n, text: "2")
            vm.handleSetLogged(exerciseID: id, setIndex: n, context: ctx)
        }
        try FinishOnceSupport.finish(vm, ctx)
        XCTAssertEqual(today.status, .completed)
        var counts = [target.targetSets]
        for n in 1...edits {
            vm.setSessionNote(exerciseID: id, text: String(repeating: "x", count: n), context: ctx)
            counts.append(target.targetSets)
        }
        return counts
    }

    func test_loadedLift_emptyTarget_theSetCountMovesOnce() throws {
        XCTAssertEqual(try setCounts("bench_press", load: 100), [4, 4, 4, 4, 4], "control: 5 sets, one fewer for the pain flag; the seeded load then marks the target as written")
    }

    func test_loadedLift_plannedTarget_theSetCountNeverMoves() throws {
        XCTAssertEqual(try setCounts("bench_press", load: 100, targetLoad: 100), [5, 5, 5, 5, 5], "control: volume regulation only runs when a target is seeded")
    }

    func test_bodyweightLift_theSetCountMovesOnce_howeverOftenTheFinishedSessionIsSaved() throws {
        XCTAssertEqual(try setCounts("pull_up", load: 0), [4, 4, 4, 4, 4], "a bodyweight target has no load, so it must not read as unseeded on every re-save")
    }
}

enum FinishOnceSupport {
    /// Finish as the app does: the recap is built, then Done.
    @MainActor
    static func finish(_ vm: SessionScreenViewModel, _ ctx: ModelContext) throws {
        try vm.persistCompletion(using: ctx, recap: vm.buildRecap(using: ctx))
    }
}
