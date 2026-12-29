import XCTest
import SwiftData
import SwiftUI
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
        hostRoots = (scene?.windows ?? []).map { ($0, $0.rootViewController) }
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

    private var counts: [Int] { ["today", "program", "history", "analytics"].map { RecomputeCounter.counts[$0] ?? 0 } }

    func test_aSave_recomputesTheShowingTabOnly_andAHiddenOneOnItsNextAppearance() async throws {
        let ctx = try store(sessions: 20)
        try await show(MainTabView(), ctx)
        for tab in [AppRoute.Tab.program, .history, .analytics, .today] { try await visit(tab) }
        RecomputeCounter.counts = [:]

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
}
