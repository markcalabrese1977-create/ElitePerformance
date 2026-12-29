import XCTest
import SwiftData
import SwiftUI
import CoreData
import Combine
@testable import ElitePerformance

/// What a save costs the screens that are not showing, and what typing costs: counted, never timed.
@MainActor
final class PerformanceGuardTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!
    private var window: UIWindow?
    private var hostRoots: [(UIWindow, UIViewController?)] = []

    private var scene: UIWindowScene? { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first }

    override func setUp() async throws {
        sandbox = DefaultsSandbox()
        AppRoute.shared.selectedTab = AppRoute.Tab.today.rawValue
        // The test process runs the app too. Its tabs follow the same selection and would be counted with ours: blank them.
        // Plain windows only. The system's (the keyboard's, once any test has focused a field) are subclasses, and replacing their
        // root view controller aborts the test process.
        hostRoots = (scene?.windows ?? []).filter { type(of: $0) == UIWindow.self }.map { ($0, $0.rootViewController) }
        for (w, _) in hostRoots { w.rootViewController = UIViewController() }
        try await wait()
    }
    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        AppRoute.shared.selectedTab = AppRoute.Tab.today.rawValue
        for (w, root) in hostRoots { w.rootViewController = root }
        hostRoots = []
        sandbox.restore()
    }

    private func wait(_ seconds: Double = 0.7) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    /// A block of `count` sessions, most of them completed with history, then a few planned ones from tomorrow on.
    private func store(sessions count: Int) throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = c.mainContext
        let block = MesoBlock(name: "Synthetic", startDate: day(-count), status: .active)
        ctx.insert(block)
        for n in 0..<count {
            let done = n < count - 5
            let items = ["bench_press", "barbell_curl"].enumerated().map { order, id -> SessionItem in
                let i = SessionItem(order: order + 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, repMin: 6, repMax: 10)
                i.plannedRepsBySet = [8, 8, 8]; i.plannedLoadsBySet = [100, 100, 100]; i.plannedRIRsBySet = [2, 2, 2]
                if done { i.actualReps = [8, 8, 8]; i.actualLoads = [100, 100, 100]; i.isCompleted = true }
                return i
            }
            let date = day(n - (count - 5) + 1)
            let s = Session(date: date, status: done ? .completed : .planned, weekIndex: n / 4 + 1, dayLabel: "Day \(n % 4 + 1)", items: items)
            s.meso = block
            s.programIndex = n + 1
            ctx.insert(s)
            if done { ctx.insert(SessionHistory(date: date, weekIndex: s.weekIndex, title: "Day", subtitle: "", totalExercises: 2, totalSets: 6, totalVolume: 4800, sessionId: s.id, exercises: [])) }
        }
        try ctx.save()
        return ctx
    }

    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: Date())! }

    private func show<V: View>(_ view: V, _ ctx: ModelContext) async throws {
        let scene = try XCTUnwrap(scene)
        let w = UIWindow(windowScene: scene)
        w.rootViewController = UIHostingController(rootView: view.injectLoadUnit().modelContainer(ctx.container))
        w.makeKeyAndVisible()
        window = w
        try await wait()
    }

    private func visit(_ tab: AppRoute.Tab) async throws { AppRoute.shared.selectedTab = tab.rawValue; try await wait() }

    private func count(_ name: String) -> Int { keep.last.map { RecomputeCounter.counts(for: $0)[name] ?? 0 } ?? 0 }
    private var counts: [Int] { ["today", "program", "history", "analytics"].map(count) }

    func test_aSave_recomputesTheShowingTabOnly_andAHiddenOneOnItsNextAppearance() async throws {
        let ctx = try store(sessions: 20)
        try await show(MainTabView(), ctx)
        for tab in [AppRoute.Tab.program, .history, .analytics, .today] { try await visit(tab) }
        RecomputeCounter.reset()

        for tab in [AppRoute.Tab.program, .history, .analytics, .today] { try await visit(tab) }
        XCTAssertEqual(counts, [0, 0, 0, 0], "nothing changed: switching back reads nothing")

        let session = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>()).first { $0.status == .planned })
        session.sessionNotes = "changed"
        try ctx.save()
        try await wait()
        XCTAssertEqual(counts, [1, 0, 0, 0], "Today shows; the other three only went stale")

        try await visit(.analytics)
        XCTAssertEqual(counts, [1, 0, 0, 1])
        try await visit(.program)
        XCTAssertEqual(counts, [1, 1, 0, 1])
        try await visit(.history)
        XCTAssertEqual(counts, [1, 1, 1, 1])
    }

    /// A screen hears the saves of its own store: a save into any other leaves it alone, and the first row of an empty store is heard.
    func test_aSaveToAnotherStore_reachesNoScreen_andAnEmptyStoresFirstSaveDoes() async throws {
        let mine = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(mine)
        var heard = 0
        let listening = DataChanges.shared.changes(of: mine).sink { heard += 1 }
        defer { listening.cancel() }
        let other = try store(sessions: 6)
        try await wait()
        XCTAssertEqual(heard, 0, "the store is empty and another one saved")

        let session = Session(date: day(1), status: .planned, weekIndex: 1, dayLabel: "A", items: [])
        mine.mainContext.insert(session)
        try mine.mainContext.save()
        try await wait()
        XCTAssertEqual(heard, 1, "the first save of this store")

        try XCTUnwrap(other.fetch(FetchDescriptor<Session>()).first).sessionNotes = "elsewhere"
        try other.save()
        try await wait()
        XCTAssertEqual(heard, 1, "another store's save")

        let second = ModelContext(mine)
        second.delete(try XCTUnwrap(second.fetch(FetchDescriptor<Session>()).first))
        try second.save()
        try await wait()
        XCTAssertEqual(heard, 2, "another context of this store, removing its last row")
    }

    /// A new unit is computed with the new unit: the screen's `compute` reads the unit it was built with, so the change has to run the
    /// one from the view as it is now.
    func test_aChangedUnit_isComputedWithTheNewUnit() async throws {
        let ctx = try store(sessions: 6)
        let unit = UnitSwitch(), data = TabData<String>()
        try await show(UnitHost(unit: unit, data: data), ctx)
        XCTAssertEqual(data.value, "lb")
        unit.value = "kg"
        try await wait()
        XCTAssertEqual(data.value, "kg")
    }

    // MARK: The gate's guard: typing on a long history

    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await wait(0.1) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    private func textFields(_ view: UIView) -> [UITextField] {
        ((view as? UITextField).map { [$0] } ?? []) + view.subviews.flatMap(textFields)
    }

    /// 300 sessions, every tab opened once, the session screen over them: five characters typed into a real field, then the pause.
    func test_guard_typingFiveCharacters_on300Sessions_recomputesNothing_andSavesAtMostOnce() async throws {
        let ctx = try store(sessions: 300)
        let today = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)])).first { $0.status == .planned })
        today.date = Date()
        try ctx.save()
        let over = SessionOverTabs.Switch()
        try await show(SessionOverTabs(over: over, session: SessionScreenViewModel(session: today)), ctx)
        for tab in [AppRoute.Tab.program, .history, .analytics, .today] { try await visit(tab) }
        XCTAssertEqual(counts, counts.map { max($0, 1) }, "every tab has read once")
        over.open = true
        let screen = try XCTUnwrap(window)
        func numberField() -> UITextField? { textFields(screen).first { $0.keyboardType == .numberPad && $0.isEnabled } }
        try await until("the set rows") { numberField() != nil }
        let field = try XCTUnwrap(numberField())
        XCTAssertTrue(field.becomeFirstResponder())
        try await wait()

        RecomputeCounter.reset()
        final class Saves { var stores: [Set<String>] = [] }
        let saves = Saves()
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { note in saves.stores.append(DataChanges.stores(savedBy: note)) }
        defer { NotificationCenter.default.removeObserver(observer) }
        let before = field.text ?? ""
        // Back to back, with no turn of the run loop between them: however slow the machine, no pause falls inside.
        for c in ["1", "2", "3", "4", "5"] { field.insertText(c) }
        try await until("the drafts to be stored") { today.items.contains { $0.setDrafts != nil } }
        try await wait()             // anything a save would set off

        XCTAssertNotEqual(field.text, before, "the characters went in")
        for name in ["analytics", "history", "program", "olderMissed", "recentlyMissed", "today"] {
            XCTAssertEqual(count(name), 0, name)
        }
        let container = try XCTUnwrap(keep.last)
        XCTAssertLessThanOrEqual(saves.stores.filter { StoreIdentity.saved($0, includes: container) }.count, 1)     // this store's only
    }

    // MARK: The coach line's history walks

    /// A screen over a history rated all 0, with today's session open.
    private func coachScreen() throws -> (ModelContext, Session, SessionScreenViewModel) {
        let ctx = try store(sessions: 40)
        for s in try ctx.fetch(FetchDescriptor<Session>()) where s.status == .completed {
            for i in s.items { i.actualRIRs = [0, 0, 0] }
        }
        EffortTracking.mode = .detailed
        let today = try XCTUnwrap(ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)])).first { $0.status == .planned })
        today.date = Date()
        try ctx.save()
        return (ctx, today, SessionScreenViewModel(session: today))
    }

    private func log(_ vm: SessionScreenViewModel, _ row: Int, _ set: Int, rir: String, _ ctx: ModelContext) {
        let id = vm.exercises[row].id
        vm.updateActualRIR(exerciseID: id, setIndex: set, text: rir)
        vm.handleSetLogged(exerciseID: id, setIndex: set, context: ctx)
    }

    /// The line a screen shows after each Log is the one computed with nothing kept, also when this session's own ratings turn the
    /// mark over and when the last Log completes the session.
    func test_coachLine_isTheSameAsAFreshOne_afterEveryLog() throws {
        let (ctx, today, vm) = try coachScreen()
        for row in 0..<2 {
            for set in 1...3 {
                log(vm, row, set, rir: "0", ctx)
                let item = try XCTUnwrap(SessionScreenViewModel.sessionItem(for: vm.exercises[row], in: today))
                XCTAssertEqual(vm.exercises[row].coachMessage, SessionScreenViewModel.coachLine(for: item, in: today, context: ctx), "row \(row) set \(set)")
            }
        }
    }

    /// Logs that change neither walk's inputs walk the history once per lift and once per screen.
    func test_coachLine_walksTheHistoryOncePerScreen() throws {
        let (ctx, today, vm) = try coachScreen()
        for (row, set) in [(0, 1), (0, 2), (0, 3), (1, 1), (1, 2)] { log(vm, row, set, rir: "2", ctx) }
        XCTAssertEqual(vm.coachHistory.cleanWalks, 2, "one per lift")
        XCTAssertEqual(vm.coachHistory.ratingWalks, 1, "one per screen")

        let all = try ctx.fetch(FetchDescriptor<Session>())
        let bench = try XCTUnwrap(today.items.first { $0.order == 1 })
        bench.actualRIRs = [0, 0, 0]
        XCTAssertTrue(vm.coachHistory.ratingsUninformative(asOf: today, allSessions: all))
        bench.actualRIRs = [2, 0, 0]
        XCTAssertFalse(vm.coachHistory.ratingsUninformative(asOf: today, allSessions: all), "this session is read afresh")
        XCTAssertEqual(vm.coachHistory.ratingWalks, 1)

        vm.refreshFromSession()
        _ = vm.coachHistory.ratingsUninformative(asOf: today, allSessions: all)
        XCTAssertEqual(vm.coachHistory.ratingWalks, 2, "read back from the store: walked again")
    }
}

/// The tabs with a session screen over them: every tab stays alive behind it, and Today, the selected one, still shows.
private struct SessionOverTabs: View {
    final class Switch: ObservableObject { @Published var open = false }
    @ObservedObject var over: Switch
    let session: SessionScreenViewModel

    var body: some View {
        ZStack {
            MainTabView()
            if over.open { NavigationStack { SessionView(viewModel: session) } }
        }
    }
}

private final class UnitSwitch: ObservableObject { @Published var value = "lb" }
/// As the screens are built: the unit is a value of the view, read by the closure that computes.
private struct UnitScreen: View {
    let unit: String
    @ObservedObject var data: TabData<String>
    var body: some View { Text(data.value ?? "").computes(data, inputs: unit) { unit } }
}
private struct UnitHost: View {
    @ObservedObject var unit: UnitSwitch
    let data: TabData<String>
    var body: some View { UnitScreen(unit: unit.value, data: data) }
}
