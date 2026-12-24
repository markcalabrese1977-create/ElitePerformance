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
    static func finish(_ vm: SessionScreenViewModel, _ ctx: ModelContext, recap: SessionRecap? = nil) throws {
        try vm.finish(using: ctx, recap: recap)
    }
}

// MARK: - A session is completed once, at Finish

@MainActor
final class FinishOnceTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private let cal = Calendar.current
    /// The day every test is built on, read from the real clock ONCE per test (never again: every later time derives from it and is pinned).
    /// TEST_RUNNER_EP_FINISH_DAY_OFFSET shifts it by whole days, to run the same tests pinned before (-1) or after (+1) the real time.
    private let anchor: Date = Calendar.current.date(byAdding: .day,
        value: Int(ProcessInfo.processInfo.environment["EP_FINISH_DAY_OFFSET"] ?? "") ?? 0, to: Date())!
    /// The moment the last set is logged: the anchor day at 18:00.
    private var workEnd: Date { cal.date(bySettingHour: 18, minute: 0, second: 0, of: anchor)! }

    private func pin(_ now: Date) {
        SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now }
        addTeardownBlock { SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
    }

    private func item(_ id: String = "bench_press", load: Double, sets: Int = 3) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: sets, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 8)
        i.plannedRepsBySet = Array(repeating: 8, count: sets)
        i.plannedLoadsBySet = Array(repeating: load, count: sets)
        i.plannedRIRsBySet = Array(repeating: 2, count: sets)
        return i
    }

    /// Today's "Upper A" (planned this morning) with one lift planned at `load`, and next week's with the same lift planned at `targetLoad`.
    private func make(load: Double = 100, targetLoad: Double = 100) throws -> (ctx: ModelContext, today: Session, source: SessionItem, target: SessionItem, container: ModelContainer) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let morning = cal.date(bySettingHour: 5, minute: 0, second: 0, of: anchor)!
        let source = item(load: load), target = item(load: targetLoad)
        let today = Session(date: morning, status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [source])
        ctx.insert(today)
        ctx.insert(Session(date: cal.date(byAdding: .day, value: 7, to: morning)!, status: .planned, weekIndex: 2, dayLabel: "Upper A", items: [target]))
        try ctx.save()
        pin(workEnd)
        return (ctx, today, source, target, c)
    }

    /// Logs every planned set at `load` x 8, RIR 2, one set every 3 minutes on the pinned clock, the last at `workEnd` (so the session
    /// starts before it ends, as a real one does), and leaves the clock pinned at `workEnd`.
    private func logAll(_ vm: SessionScreenViewModel, _ ctx: ModelContext, load: Double) {
        let rows = vm.exercises.flatMap { ex in ex.sets.filter { ex.isPlannedRow($0) }.map { (ex.id, $0.index) } }
        for (n, (id, index)) in rows.enumerated() {
            pin(workEnd.addingTimeInterval(Double(n - (rows.count - 1)) * 180))
            vm.updateActualLoad(exerciseID: id, setIndex: index, text: "\(Int(load))")
            vm.updateActualReps(exerciseID: id, setIndex: index, text: "8")
            vm.updateActualRIR(exerciseID: id, setIndex: index, text: "2")
            vm.handleSetLogged(exerciseID: id, setIndex: index, context: ctx)
        }
        pin(workEnd)
    }

    private func histories(_ container: ModelContainer, for s: Session) throws -> [SessionHistory] {
        let id = s.id
        return try ModelContext(container).fetch(FetchDescriptor<SessionHistory>()).filter { $0.sessionId == id }
    }

    /// What a fresh context reads from the store: the saved status.
    private func savedStatus(_ container: ModelContainer, of s: Session) throws -> SessionStatus? {
        let id = s.id
        return try ModelContext(container).fetch(FetchDescriptor<Session>()).first { $0.id == id }?.status
    }

    private func launch(_ container: ModelContainer, at now: Date) {
        pin(now)
        let ctx = ModelContext(container)
        for b in StartupBackfills.registered { b.run(ctx) }
    }

    private func exported(_ ctx: ModelContext, _ s: Session) throws -> Data {
        let root = try BackupTestSupport.exportJSON(ctx)
        let sessions = try XCTUnwrap(root["sessions"] as? [[String: Any]])
        let mine = try XCTUnwrap(sessions.first { ($0["id"] as? String) == s.id?.uuidString })
        return try JSONSerialization.data(withJSONObject: mine, options: [.sortedKeys])
    }

    // I1

    func test_theLastSet_doesNotComplete_finishDoes_withItsHistoryRowInTheSameSave() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        XCTAssertTrue(vm.isSessionComplete, "every planned row is done")
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress, "every set logged is not Finish")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
        XCTAssertEqual(f.target.suggestedLoad, 100, "nothing is carried forward before Finish")
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .completed)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
        XCTAssertGreaterThan(f.target.suggestedLoad, 100, "the first carry-forward pass ran inside Finish")
    }

    // I3

    func test_finishTappedLater_dateAndCompletedAtAreTheLastSet_notTheTap() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        pin(workEnd.addingTimeInterval(30 * 60))
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.today.completedAt, workEnd)
        XCTAssertEqual(f.today.date, workEnd)
        XCTAssertEqual(f.today.appDuration, f.today.startedAt.map { workEnd.timeIntervalSince($0) })
    }

    // I2

    func test_reducedToggledAfterTheLastSet_thenFinish_nextWeeksPlanHolds() throws {
        let control = try make()
        let cvm = SessionScreenViewModel(session: control.today)
        logAll(cvm, control.ctx, load: 100)
        try FinishOnceSupport.finish(cvm, control.ctx)
        XCTAssertGreaterThan(control.target.suggestedLoad, 100, "control: the same session, not reduced, earns an increase")

        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        vm.setReduced(true, using: f.ctx)                       // the Finish step's offer, after the last set
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.target.suggestedLoad, 100, "reduced: the plan holds")
        XCTAssertEqual(f.target.plannedLoadsBySet, [100, 100, 100])
        XCTAssertNil(f.target.coachNote)
    }

    func test_overrideReasonChosenInTheRecap_reachesCarryForward() throws {
        // Next week holds a stale 110; the lifter went lighter (80) on a 100 plan.
        let control = try make(load: 100, targetLoad: 110)
        let cvm = SessionScreenViewModel(session: control.today)
        logAll(cvm, control.ctx, load: 80)
        try FinishOnceSupport.finish(cvm, control.ctx)
        XCTAssertNotEqual(control.target.suggestedLoad, 110, "control: with no reason, the lighter session is written onto next week")

        let f = try make(load: 100, targetLoad: 110)
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 80)
        let recap = vm.buildRecap(using: f.ctx)                 // the recap is on screen
        f.source.loadOverrideReason = .jointTenderness          // LoadOverridePromptRow's write
        try FinishOnceSupport.finish(vm, f.ctx, recap: recap)   // Done
        XCTAssertEqual(f.target.suggestedLoad, 110, "a suppressing reason: nothing is written onto next week")
        XCTAssertEqual(f.target.plannedLoadsBySet, [110, 110, 110])
    }

    // I5

    func test_finishTappedTwice_writesNoBaseline_andLeavesTheCompletedItemByteIdentical() throws {
        let f = try make(load: 0, targetLoad: 0)                // a zero-plan lift: the first finish adopts what was lifted
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.source.suggestedLoad, 100, "the first finish adopts the lifted load as the baseline")
        // The same finished item with a zero plan again (as a swap on a completed session leaves it): a second Finish must not adopt.
        f.source.suggestedLoad = 0; f.source.plannedLoadsBySet = [0, 0, 0]; try f.ctx.save()
        let reopened = SessionScreenViewModel(session: f.today)
        reopened.persist(using: f.ctx)                           // the settling save every reopened session gets
        let before = try exported(f.ctx, f.today)
        try FinishOnceSupport.finish(reopened, f.ctx)
        XCTAssertEqual(f.source.suggestedLoad, 0, "no baseline write")
        XCTAssertEqual(try exported(f.ctx, f.today), before, "the completed session is byte-identical")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1, "and it still has one history row")
    }

    func test_addSetOnAFinishedSession_thenFinishAgain_neverAdoptsABaseline() throws {
        let f = try make(load: 0, targetLoad: 0)
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        try FinishOnceSupport.finish(vm, f.ctx)
        f.source.suggestedLoad = 0; f.source.plannedLoadsBySet = [0, 0, 0]; try f.ctx.save()
        let reopened = SessionScreenViewModel(session: f.today)
        reopened.addSet(toExerciseID: reopened.exercises[0].id, context: f.ctx)
        XCTAssertEqual(f.today.status, .inProgress, "a new unlogged set: the session is open again")
        logAll(reopened, f.ctx, load: 100)
        try FinishOnceSupport.finish(reopened, f.ctx)
        XCTAssertEqual(f.today.status, .completed)
        XCTAssertEqual(f.source.suggestedLoad, 0, "finishing again never adopts a baseline")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
    }

    // I4

    func test_allSetsLogged_appClosed_launchNextDay_isFinished_withItsHistoryRow_datedTheDayOfTheWork() throws {
        let f = try make()
        logAll(SessionScreenViewModel(session: f.today), f.ctx, load: 100)       // ...and the app is closed without Finish
        launch(f.container, at: cal.date(byAdding: .day, value: 1, to: cal.date(bySettingHour: 7, minute: 0, second: 0, of: anchor)!)!)
        let ctx = ModelContext(f.container)
        let id = f.today.id
        let s = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.id == id })
        XCTAssertEqual(s.status, .completed)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 1)
        XCTAssertEqual(s.date, workEnd, "the day (and time) of the work, not of the launch")
        XCTAssertEqual(s.completedAt, workEnd)
        XCTAssertEqual(try histories(f.container, for: f.today).first?.date, workEnd)
        let targetLoad = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.weekIndex == 2 }?.items.first?.suggestedLoad)
        XCTAssertGreaterThan(targetLoad, 100, "finished through the same finish(): carry-forward ran")
    }

    func test_allSetsLogged_appClosed_launchTheSameDay_isStillInProgress() throws {
        let f = try make()
        logAll(SessionScreenViewModel(session: f.today), f.ctx, load: 100)
        launch(f.container, at: workEnd.addingTimeInterval(3 * 3600))            // 21:00 the same day
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress)
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
    }

    func test_launchNextDay_leavesASessionWithAnUnloggedPlannedRowAlone() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        let ex = vm.exercises[0]
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 1, text: "100"); vm.updateActualReps(exerciseID: ex.id, setIndex: 1, text: "8")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: f.ctx)
        launch(f.container, at: workEnd.addingTimeInterval(24 * 3600))
        XCTAssertEqual(try savedStatus(f.container, of: f.today), .inProgress, "one of three sets logged: not auto-finished")
        XCTAssertEqual(try histories(f.container, for: f.today).count, 0)
    }

    // Finishing again rewrites the history row's exercises: the old rows are deleted, never left in the store with no parent.

    func test_finishThenFinishAgainTwice_everyHistoryExerciseRowInTheStoreIsAttached() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        logAll(vm, f.ctx, load: 100)
        try FinishOnceSupport.finish(vm, f.ctx)
        for _ in 0..<2 {
            // Complete on a session opened already finished: a new screen on the completed session, then Done.
            let again = SessionScreenViewModel(session: f.today)
            XCTAssertTrue(again.isSessionComplete)
            try FinishOnceSupport.finish(again, f.ctx)
        }
        let read = ModelContext(f.container)
        let histories = try read.fetch(FetchDescriptor<SessionHistory>())
        XCTAssertEqual(histories.count, 1, "finishing again rewrites the one history row")
        let attached = histories.reduce(0) { $0 + $1.exercises.count }
        XCTAssertEqual(attached, 1)
        XCTAssertEqual(try read.fetchCount(FetchDescriptor<SessionHistoryExercise>()), attached,
                       "every history-exercise row in the store belongs to a history row")
    }
}

// MARK: - Finish once on a real backup (Mark's Dec 18 18:16 backup: the Dec 19 Legs A, week 2 of the wave block), clock pinned to Dec 19 2026

/// TEST_RUNNER_EP_FINISH_1218: the backup. Each test restores it (completion flags cleared), launches on Dec 19 at 07:00, logs every planned set of
/// the Dec 19 Legs A at its planned load and planned reps through the session view model (RIR left as the row leaves it) with the clock at 18:00,
/// then finishes (or does not) the way the scenario says. "Before" is the store after the last set is logged; every table compares against it.
@MainActor
final class FinishOnceRealBackupTests: XCTestCase {
    private let cal = Calendar.current
    private var keep: [ModelContainer] = []

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    private var morning: Date { at(2026, 12, 19, 7) }
    private var workEnd: Date { at(2026, 12, 19, 18) }
    private var finishTap: Date { at(2026, 12, 19, 18, 5) }

    private func pin(_ now: Date) { SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now } }

    private struct Change: Equatable { let key: String; let row: String }   // key: session/item/field; row: the printed line
    private struct Run {
        let container: ModelContainer, ctx: ModelContext, session: Session, vm: SessionScreenViewModel
        let before: [String: Any], historiesBefore: Int, sessionId: String
    }

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_FINISH_1218"], FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("set TEST_RUNNER_EP_FINISH_1218")
        }
        let sandbox = DefaultsSandbox()
        addTeardownBlock { sandbox.restore(); SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
    }

    private var path: String { ProcessInfo.processInfo.environment["EP_FINISH_1218"]! }

    /// Restore, the Dec 19 morning launch, then every planned set logged at 18:00. Returns the store as it stands after the last set.
    private func start() throws -> Run {
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        pin(morning)
        StartupBackfills.run(using: c)
        let afterLaunch = try export(c)

        let ctx = ModelContext(c)
        let day = at(2026, 12, 19, 0)
        let session = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first {
            $0.dayLabel == "Legs A" && cal.isDate($0.date, inSameDayAs: day) && $0.status == .planned
        }, "the Dec 19 Legs A is planned")
        XCTAssertEqual(session.weekIndex, 2)
        pin(workEnd)
        let vm = SessionScreenViewModel(session: session)
        let rows = vm.exercises.flatMap { ex in ex.sets.filter { ex.isPlannedRow($0) }.map { (ex.id, ex.name, $0.index, $0.plannedLoadText, $0.plannedReps) } }
        for (id, name, index, load, reps) in rows {
            print("FINISH| log \(name) set \(index): \(load) x \(reps)")
            vm.updateActualLoad(exerciseID: id, setIndex: index, text: load)
            vm.updateActualReps(exerciseID: id, setIndex: index, text: "\(reps)")
            vm.handleSetLogged(exerciseID: id, setIndex: index, context: ctx)
        }
        XCTAssertTrue(vm.isSessionComplete, "every planned row is logged")
        let before = try export(c)
        let logging = changes(afterLaunch, before, excluding: session.id!.uuidString)
        print("FINISH| logging the sets changed \(logging.count) field(s) outside the Dec 19 session")
        for l in logging { print("FINISH|   logging: \(l.row)") }
        XCTAssertEqual(logging.map(\.row), [], "logging sets carries nothing forward")
        XCTAssertEqual(try savedStatus(c, session.id!), .inProgress)
        return Run(container: c, ctx: ctx, session: session, vm: vm, before: before, historiesBefore: try histories(c).count, sessionId: session.id!.uuidString)
    }

    private func export(_ c: ModelContainer) throws -> [String: Any] { try BackupTestSupport.exportJSON(ModelContext(c)) }
    private func histories(_ c: ModelContainer) throws -> [SessionHistory] { try ModelContext(c).fetch(FetchDescriptor<SessionHistory>()) }
    private func savedStatus(_ c: ModelContainer, _ id: UUID) throws -> SessionStatus? { try ModelContext(c).fetch(FetchDescriptor<Session>()).first { $0.id == id }?.status }
    private func savedSession(_ c: ModelContainer, _ id: String) throws -> Session { try XCTUnwrap(ModelContext(c).fetch(FetchDescriptor<Session>()).first { $0.id?.uuidString == id }) }

    private static let iso: ISO8601DateFormatter = ISO8601DateFormatter()
    private func localDay(_ s: Any?) -> String {
        guard let t = s as? String, let d = Self.iso.date(from: t) else { return "\(s ?? "-")" }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd EEE"; return f.string(from: d)
    }
    private func flat(_ v: Any, _ path: String, _ out: inout [String: String]) {
        if let d = v as? [String: Any] { for (k, x) in d { flat(x, path.isEmpty ? k : path + "." + k, &out) } }
        else if let a = v as? [Any] { out[path] = "[" + a.map { "\($0)" }.joined(separator: ", ") + "]" }
        else { out[path] = "\(v)" }
    }

    /// Every field that differs, per session and item, `updatedAt` aside. `excluding`: a session reported on its own.
    private func changes(_ a: [String: Any], _ z: [String: Any], excluding: String? = nil, only: String? = nil) -> [Change] {
        func byId(_ r: [String: Any]) -> [String: [String: Any]] {
            Dictionary(uniqueKeysWithValues: ((r["sessions"] as? [[String: Any]]) ?? []).compactMap { s in (s["id"] as? String).map { ($0, s) } })
        }
        let sa = byId(a), sz = byId(z)
        var out: [Change] = []
        for id in Set(sa.keys).union(sz.keys).sorted(by: { (sa[$0]?["date"] as? String ?? "") < (sa[$1]?["date"] as? String ?? "") }) {
            if let excluding, id == excluding { continue }
            if let only, id != only { continue }
            guard let x = sa[id], let y = sz[id] else { out.append(Change(key: id, row: "session \(id) \(sa[id] == nil ? "appeared" : "disappeared")")); continue }
            let head = "\(localDay(x["date"])) W\(x["weekInMeso"] ?? "?") \(x["dayLabel"] ?? "?") [\(x["statusRaw"] ?? "?")]"
            var fx: [String: String] = [:], fy: [String: String] = [:]
            var xs = x, ys = y; xs.removeValue(forKey: "items"); ys.removeValue(forKey: "items")
            flat(xs, "", &fx); flat(ys, "", &fy)
            for f in Set(fx.keys).union(fy.keys).sorted() where !f.hasSuffix("updatedAt") && fx[f] != fy[f] {
                out.append(Change(key: "\(id)/\(f)", row: "\(head) | session | \(f) | \(fx[f] ?? "-") -> \(fy[f] ?? "-")"))
            }
            let ix = Dictionary(uniqueKeysWithValues: ((x["items"] as? [[String: Any]]) ?? []).compactMap { i in (i["id"] as? String).map { ($0, i) } })
            let iy = Dictionary(uniqueKeysWithValues: ((y["items"] as? [[String: Any]]) ?? []).compactMap { i in (i["id"] as? String).map { ($0, i) } })
            for iid in Set(ix.keys).union(iy.keys).sorted(by: { (ix[$0]?["order"] as? Int ?? 99) < (ix[$1]?["order"] as? Int ?? 99) }) {
                var gx: [String: String] = [:], gy: [String: String] = [:]
                if let i = ix[iid] { flat(i, "", &gx) }; if let i = iy[iid] { flat(i, "", &gy) }
                let name = (ix[iid] ?? iy[iid])?["exerciseNameSnapshot"] as? String ?? (ix[iid] ?? iy[iid])?["exerciseId"] as? String ?? iid
                for f in Set(gx.keys).union(gy.keys).sorted() where !f.hasSuffix("updatedAt") && gx[f] != gy[f] {
                    out.append(Change(key: "\(id)/\(iid)/\(f)", row: "\(head) | \(name) | \(f) | \(gx[f] ?? "-") -> \(gy[f] ?? "-")"))
                }
            }
        }
        return out
    }
    private func isLoad(_ c: Change) -> Bool {
        let f = c.key.split(separator: "/").last.map(String.init) ?? ""
        return f.hasPrefix("suggestedLoad") || f.hasPrefix("plannedLoadsBySet") || f.hasPrefix("nextSuggestedLoad")
    }
    private func table(_ title: String, _ cs: [Change], own: [Change], histories: (Int, Int)) {
        print("FINISH| ==== \(title): \(cs.count) change(s) outside the Dec 19 session; history rows \(histories.0) -> \(histories.1)")
        print("FINISH|   date W label [status] | item | field | before -> after")
        for c in cs { print("FINISH|   \(c.row)") }
        print("FINISH|   -- the Dec 19 session itself (\(own.count)):")
        for c in own { print("FINISH|   \(c.row)") }
    }

    /// The sessions a change is in, as "yyyy-MM-dd EEE W? label".
    private func sessionsTouched(_ cs: [Change]) -> Set<String> { Set(cs.map { String($0.row.split(separator: "|").first ?? "").trimmingCharacters(in: .whitespaces) }) }
    private func jan2LegsA(_ before: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap(((before["sessions"] as? [[String: Any]]) ?? []).first { ($0["dayLabel"] as? String) == "Legs A" && localDay($0["date"]).hasPrefix("2027-01-02") })
    }

    /// Scenario 1, also every other scenario's control: finish with no recap choices.
    private func normal() throws -> (run: Run, other: [Change]) {
        let r = try start()
        pin(finishTap)
        try FinishOnceSupport.finish(r.vm, r.ctx, recap: r.vm.buildRecap(using: r.ctx))
        let after = try export(r.container)
        return (r, changes(r.before, after, excluding: r.sessionId))
    }

    func test_1_normalFinish_changesOnlyTheJan2LegsA_andAddsOneHistoryRow() throws {
        let (r, other) = try normal()
        let after = try export(r.container)
        let h = try histories(r.container)
        table("1 Normal finish", other, own: changes(r.before, after, only: r.sessionId), histories: (r.historiesBefore, h.count))
        XCTAssertEqual(try savedStatus(r.container, r.session.id!), .completed)
        XCTAssertEqual(h.count, r.historiesBefore + 1)
        XCTAssertEqual(h.filter { $0.sessionId == r.session.id }.count, 1)
        let jan2 = try jan2LegsA(r.before)
        XCTAssertFalse(other.isEmpty, "the finish carries forward")
        XCTAssertEqual(Set(other.map { String($0.key.split(separator: "/")[0]) }), [jan2["id"] as! String], "only the Jan 2 Legs A changes: \(sessionsTouched(other))")
    }

    func test_2_reducedOnTheFinishSheet_changesNoPlannedLoadAnywhere() throws {
        let r = try start()
        pin(finishTap)
        r.vm.setReduced(true, using: r.ctx)               // the Finish sheet's offer
        try FinishOnceSupport.finish(r.vm, r.ctx, recap: r.vm.buildRecap(using: r.ctx))
        let after = try export(r.container)
        let other = changes(r.before, after, excluding: r.sessionId), own = changes(r.before, after, only: r.sessionId)
        table("2 Reduced on the finish sheet", other, own: own, histories: (r.historiesBefore, try histories(r.container).count))
        XCTAssertEqual(try savedStatus(r.container, r.session.id!), .completed)
        XCTAssertEqual(try histories(r.container).count, r.historiesBefore + 1)
        XCTAssertEqual((other + own).filter(isLoad).map(\.row), [], "reduced: no planned load changes anywhere")
    }

    func test_3_walkAway_sameDayLaunchLeavesItInProgress_nextDayLaunchFinishesItAsScenario1() throws {
        let control = try normal().other

        let r = try start()
        pin(at(2026, 12, 19, 21))                          // walked away; the app opens again that evening
        StartupBackfills.run(using: r.container)
        let evening = try export(r.container)
        let sameDay = changes(r.before, evening)
        table("3a Walk away, launch Dec 19 21:00", sameDay.filter { !$0.key.hasPrefix(r.sessionId) }, own: sameDay.filter { $0.key.hasPrefix(r.sessionId) }, histories: (r.historiesBefore, try histories(r.container).count))
        XCTAssertEqual(try savedStatus(r.container, r.session.id!), .inProgress)
        XCTAssertEqual(try histories(r.container).count, r.historiesBefore)
        XCTAssertEqual(sameDay.map(\.row), [], "the same-day launch changes nothing")

        pin(at(2026, 12, 20, 7))                           // the next morning
        StartupBackfills.run(using: r.container)
        let next = try export(r.container)
        let other = changes(r.before, next, excluding: r.sessionId)
        table("3b Walk away, launch Dec 20 07:00", other, own: changes(r.before, next, only: r.sessionId), histories: (r.historiesBefore, try histories(r.container).count))
        let s = try savedSession(r.container, r.sessionId)
        XCTAssertEqual(s.status, .completed)
        XCTAssertTrue(cal.isDate(s.date, inSameDayAs: workEnd), "dated Dec 19, the day of the work: \(s.date)")
        XCTAssertEqual(s.completedAt, workEnd)
        let h = try histories(r.container)
        XCTAssertEqual(h.count, r.historiesBefore + 1)
        XCTAssertEqual(h.filter { $0.sessionId == s.id }.count, 1)
        XCTAssertEqual(h.first { $0.sessionId == s.id }.map { cal.isDate($0.date, inSameDayAs: workEnd) }, true)
        let onlyIn3 = other.filter { c in !control.contains(c) }, onlyIn1 = control.filter { c in !other.contains(c) }
        print("FINISH|   3b vs 1: \(onlyIn3.count) change(s) only in 3b, \(onlyIn1.count) only in 1")
        for c in onlyIn3 { print("FINISH|   only in 3b: \(c.row)") }
        for c in onlyIn1 { print("FINISH|   only in 1:  \(c.row)") }
        XCTAssertEqual(other.map(\.row), control.map(\.row), "the launch pass finishes it with scenario 1's planned changes")
    }

    func test_4_overrideReasonInTheRecap_holdsThatLiftsJan2Load_othersMatchScenario1() throws {
        let control = try normal()
        let jan2 = try jan2LegsA(control.run.before)
        let jan2Id = jan2["id"] as! String
        let jan2Items = (jan2["items"] as? [[String: Any]]) ?? []
        // The lift: the first (by order) whose Jan 2 load scenario 1 changes.
        let changedLoad = control.other.filter(isLoad)
        let lift = try XCTUnwrap(jan2Items.sorted { ($0["order"] as? Int ?? 0) < ($1["order"] as? Int ?? 0) }.first { i in
            changedLoad.contains { $0.key.hasPrefix("\(jan2Id)/\(i["id"] as! String)/") }
        }, "scenario 1 changes at least one Jan 2 load")
        let exerciseId = lift["exerciseId"] as! String, liftItemId = lift["id"] as! String

        let r = try start()
        pin(finishTap)
        let recap = r.vm.buildRecap(using: r.ctx)                        // the recap is on screen
        let source = try XCTUnwrap(r.session.items.first { $0.exerciseId == exerciseId })
        // The recap's own condition for showing the "went lighter" row (SessionRecapSheet.itemsNeedingPrompt).
        let offered = recap.exercises.compactMap(\.sessionItem).filter { i in
            i.suggestedLoad > 0 && i.actualLoads.filter { $0 > 0 && $0 < i.suggestedLoad * 0.85 }.count >= 2
        }.map(\.exerciseId)
        print("FINISH| 4: the recap offers a load-override reason for \(offered.isEmpty ? "no lift" : offered.joined(separator: ", ")); chosen: \(lift["exerciseNameSnapshot"] ?? exerciseId) (Joint tenderness)")
        source.loadOverrideReason = .jointTenderness                       // LoadOverridePromptRow's write
        try FinishOnceSupport.finish(r.vm, r.ctx, recap: recap)            // Done
        let after = try export(r.container)
        let other = changes(r.before, after, excluding: r.sessionId)
        table("4 Override reason on \(lift["exerciseNameSnapshot"] ?? exerciseId)", other, own: changes(r.before, after, only: r.sessionId), histories: (r.historiesBefore, try histories(r.container).count))
        let liftPrefix = "\(jan2Id)/\(liftItemId)/"
        XCTAssertEqual(other.filter { $0.key.hasPrefix(liftPrefix) && isLoad($0) }.map(\.row), [], "the lift's Jan 2 load is held")
        XCTAssertEqual(other.filter { !$0.key.hasPrefix(liftPrefix) }.map(\.row), control.other.filter { !$0.key.hasPrefix(liftPrefix) }.map(\.row),
                       "every other change matches scenario 1")
    }
}

// MARK: - A carried-forward note never cites a load that was not written

@MainActor
final class CarryForwardNoteLoadTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private let cal = Calendar.current
    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }

    private func container() throws -> ModelContainer {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return c
    }

    /// Mark's Dec 18 18:16 backup, the Dec 18 Push A finished again onto the empty Jan 1 Push A it found. The projection reads the Dec 12 A week (286,
    /// rounded to 285); the coach writes the 251 lifted on Dec 18.
    func test_dec18PushA_jan1SmithBench_is251_withNo285Note() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_FINISH_1218"], FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("set TEST_RUNNER_EP_FINISH_1218")
        }
        let sandbox = DefaultsSandbox()
        addTeardownBlock { sandbox.restore() }
        let c = try container()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        let all = try ctx.fetch(FetchDescriptor<Session>())
        func pushA(_ day: Date) throws -> Session { try XCTUnwrap(all.first { $0.dayLabel == "Push A" && cal.isDate($0.date, inSameDayAs: day) }) }
        let source = try pushA(at(2026, 12, 18))
        let bench = "custom_e21e1941-76ac-4750-94fe-22f6518c1e86"
        let target = try XCTUnwrap(pushA(at(2027, 1, 1)).items.first { $0.exerciseId == bench })
        // As the finish found it (the Dec 18 13:29 backup): no load, no note.
        target.suggestedLoad = 0; target.plannedLoadsBySet = [0, 0, 0, 0]; target.coachNote = nil
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: source, now: at(2026, 12, 18, 18))
        XCTAssertEqual(target.suggestedLoad, 251)
        XCTAssertEqual(target.plannedLoadsBySet, [251, 251, 251, 251])
        XCTAssertNil(target.coachNote, "the projection's 285 was not written, so no note cites it")
    }

    /// Last week 100 x 6 (clean), today `todayLoad` x 6, next week empty. The projection reads last week: 100, one clean session.
    private func carry(todayLoad: Double) throws -> SessionItem {
        let ctx = ModelContext(try container())
        let now = at(2026, 12, 18, 18)
        func item(_ load: Double, logged: Bool) -> SessionItem {
            let i = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 8)
            i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [load, load, load]; i.plannedRIRsBySet = [2, 2, 2]
            if logged { i.actualReps = [6, 6, 6]; i.actualLoads = [load, load, load]; i.actualRIRs = [2, 2, 2] }
            return i
        }
        let target = item(0, logged: false)
        ctx.insert(Session(date: at(2026, 12, 11, 12), status: .completed, weekIndex: 1, dayLabel: "Upper A", items: [item(100, logged: true)]))
        let today = Session(date: at(2026, 12, 18, 12), status: .completed, weekIndex: 2, dayLabel: "Upper A", items: [item(todayLoad, logged: true)])
        ctx.insert(today)
        ctx.insert(Session(date: at(2026, 12, 25, 12), status: .planned, weekIndex: 3, dayLabel: "Upper A", items: [target]))
        try ctx.save()
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: today, now: now)
        return target
    }

    func test_theNoteIsWritten_onlyWhenItsLoadIsTheLoadWritten() throws {
        let same = try carry(todayLoad: 100)
        XCTAssertEqual(same.suggestedLoad, 100)
        XCTAssertEqual(same.coachNote, "ℹ️ One more clean session at 100 earns the increase.", "control: the note's load is the plan's load")
        let other = try carry(todayLoad: 90)
        XCTAssertEqual(other.suggestedLoad, 90, "the load written follows today's session")
        XCTAssertNil(other.coachNote)
    }
}

// MARK: - A short item's note ends with what the next session got

@MainActor
final class ShortItemEndingTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private let cal = Calendar.current
    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }
    private func pin(_ now: Date) {
        SessionScreenViewModel.clock = { now }; PlaceholderRefresh.clock = { now }
        addTeardownBlock { SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
    }
    private func container() throws -> ModelContainer {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return c
    }

    /// Dec 18 "Upper A" (3 sets planned at `load`) in a block, and unless `next` is nil the Dec 25 one, planned at `next`.
    private func make(_ exerciseId: String = "bench_press", load: Double = 100, next: Double? = 90, nextEdited: Bool = false) throws -> (ctx: ModelContext, today: Session, target: SessionItem?) {
        let ctx = ModelContext(try container())
        func item(_ load: Double) -> SessionItem {
            let i = SessionItem(order: 1, exerciseId: exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, repMin: 6, repMax: 8)
            i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [load, load, load]; i.plannedRIRsBySet = [2, 2, 2]
            return i
        }
        let block = MesoBlock(name: "B", startDate: at(2026, 12, 14), status: .active, totalWeeks: 4)
        ctx.insert(block)
        let today = Session(date: at(2026, 12, 18, 5), status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [item(load)])
        today.meso = block; ctx.insert(today)
        var target: SessionItem?
        if let next {
            let t = item(next); t.planEdited = nextEdited; target = t
            let s = Session(date: at(2026, 12, 25, 5), status: .planned, weekIndex: 2, dayLabel: "Upper A", items: [t])
            s.meso = block; ctx.insert(s)
        }
        try ctx.save()
        pin(at(2026, 12, 18, 18))
        return (ctx, today, target)
    }

    /// Logs the first `sets` sets at `load` x 8 and skips the rest (fatigue).
    private func log(_ vm: SessionScreenViewModel, _ ctx: ModelContext, sets: Int, load: Double = 100) {
        let id = vm.exercises[0].id
        for n in 1...3 {
            if n > sets { vm.skipSet(exerciseID: id, setIndex: n, reason: .fatigue, context: ctx); continue }
            vm.updateActualLoad(exerciseID: id, setIndex: n, text: "\(Int(load))")
            vm.updateActualReps(exerciseID: id, setIndex: n, text: "8")
            vm.updateActualRIR(exerciseID: id, setIndex: n, text: "2")
            vm.handleSetLogged(exerciseID: id, setIndex: n, context: ctx)
        }
    }

    private func assertNote(_ vm: SessionScreenViewModel, _ s: Session, _ text: String, line: UInt = #line) {
        XCTAssertEqual(vm.exercises[0].coachMessage, text, "on screen", line: line)
        XCTAssertEqual(s.items[0].coachNote, text, "saved", line: line)
    }

    func test_trueHold_promisesNothingAtLogTime_thenNamesTheHeldLoad() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        log(vm, f.ctx, sets: 2)
        assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue).")
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.target?.plannedLoadsBySet, [100, 100, 100], "the load performed is held")
        assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue) — load held at 100 next time.")
    }

    /// Performed lighter than planned: the held load is not this item's plan, and the note still shows when the session is opened again.
    func test_holdOfALoadOtherThanThePlan_isStillShownWhenReopened() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        log(vm, f.ctx, sets: 2, load: 80)
        try FinishOnceSupport.finish(vm, f.ctx)
        assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue) — load held at 80 next time.")
        XCTAssertEqual(SessionScreenViewModel(session: f.today).exercises[0].coachMessage, f.today.items[0].coachNote)
    }

    func test_editedNextSession_statesItsOwnLoad() throws {
        let f = try make(next: 90, nextEdited: true)
        f.target?.plannedLoadsBySet = [110, 110, 110]          // a hand edit writes the slots, not the suggested load
        let vm = SessionScreenViewModel(session: f.today)
        log(vm, f.ctx, sets: 2)
        try FinishOnceSupport.finish(vm, f.ctx)
        assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue) — 110 next time.")
    }

    func test_noNextSession_andABodyweightLift_haveNoEnding() throws {
        for f in [try make(next: nil), try make("pull_up", load: 0, next: 0)] {
            let vm = SessionScreenViewModel(session: f.today)
            log(vm, f.ctx, sets: 2, load: 0 + (f.target == nil ? 100 : 0))
            try FinishOnceSupport.finish(vm, f.ctx)
            assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue).")
        }
    }

    func test_reduced_saysThePlanIsUnchanged() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        log(vm, f.ctx, sets: 2)
        vm.setReduced(true, using: f.ctx)
        try FinishOnceSupport.finish(vm, f.ctx)
        XCTAssertEqual(f.target?.plannedLoadsBySet, [90, 90, 90], "the plan holds")
        assertNote(vm, f.today, "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue) — reduced session, your plan is unchanged.")
    }

    /// The finished session saved again: a set corrected to another load rewrites next week, and the ending follows it.
    func test_reSave_followsTheNewWrite_andLeavesTheNoteAloneOnceTheNextSessionIsDone() throws {
        let f = try make()
        let vm = SessionScreenViewModel(session: f.today)
        log(vm, f.ctx, sets: 2)
        try FinishOnceSupport.finish(vm, f.ctx)
        let again = SessionScreenViewModel(session: f.today)
        let id = again.exercises[0].id
        for n in 1...2 {
            again.updateActualLoad(exerciseID: id, setIndex: n, text: "95")
            again.handleSetLogged(exerciseID: id, setIndex: n, context: f.ctx)
        }
        XCTAssertEqual(f.today.status, .completed)
        XCTAssertEqual(f.target?.plannedLoadsBySet, [95, 95, 95])
        let text = "ℹ️ 2 of 3 planned sets logged (1 flagged fatigue) — load held at 95 next time."
        assertNote(again, f.today, text)

        let next = try XCTUnwrap(f.ctx.fetch(FetchDescriptor<Session>()).first { $0.weekIndex == 2 })
        next.status = .completed; try f.ctx.save()
        again.setSessionNote(exerciseID: id, text: "x", context: f.ctx)
        assertNote(again, f.today, text)
    }

    /// Mark's Dec 15 Push B pushdown: 0 of 3 sets, planned at 100. The next one (Dec 28) as it stands in the backup, at 95, and an empty one, which
    /// this Finish fills at 97.5. The note says which, and never "held".
    func test_dec15Pushdown_statesTheNextSessionsActualLoad() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_FINISH_1218"], FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("set TEST_RUNNER_EP_FINISH_1218")
        }
        let sandbox = DefaultsSandbox()
        addTeardownBlock { sandbox.restore() }
        for (empty, written, next) in [(false, 95.0, "95 next time"), (true, 97.5, "97.5 next time")] {
            let c = try container()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
            let ctx = ModelContext(c)
            pin(at(2026, 12, 15, 18))
            let all = try ctx.fetch(FetchDescriptor<Session>())
            for s in all where s.date > at(2026, 12, 16) && s.status == .completed { s.status = .planned }     // not yet done on Dec 15
            func pushB(_ day: Date) throws -> Session { try XCTUnwrap(all.first { $0.dayLabel == "Push B" && cal.isDate($0.date, inSameDayAs: day) }) }
            let dec15 = try pushB(at(2026, 12, 15))
            let pushdown = "cable_tricep_rope_pushdown"
            let target = try XCTUnwrap(pushB(at(2026, 12, 28)).items.first { $0.exerciseId == pushdown })
            if empty { target.suggestedLoad = 0; target.plannedLoadsBySet = [0, 0, 0]; target.coachNote = nil }
            dec15.status = .inProgress
            try ctx.save()
            let vm = SessionScreenViewModel(session: dec15)
            try FinishOnceSupport.finish(vm, ctx)
            XCTAssertEqual(dec15.status, .completed)
            XCTAssertEqual(target.suggestedLoad, written)
            let note = "ℹ️ 0 of 3 planned sets logged (3 flagged disruption) — \(next)."
            XCTAssertEqual(dec15.items.first { $0.exerciseId == pushdown }?.coachNote, note)
            XCTAssertEqual(vm.exercises.first { $0.exerciseId == pushdown }?.coachMessage, note)
        }
    }
}
