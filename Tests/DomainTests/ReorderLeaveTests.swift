import XCTest
import SwiftUI
import SwiftData
import Combine
@testable import ElitePerformance

/// A day editor that closes with an order change not asked about asks afterwards, over whatever is then showing. The real screen in a
/// real tab bar: it is closed the ways UIKit closes it (a pop for Back and swipe, a pop to root for the tab tapped again, a tab change).
@MainActor
final class ReorderLeaveTests: BlockRescheduleTestCase {

    private final class Route: ObservableObject {
        @Published var path = [1]
        @Published var tab = 0
    }

    private struct Host: View {
        @ObservedObject var route: Route
        let session: Session
        var body: some View {
            TabView(selection: $route.tab) {
                NavigationStack(path: $route.path) {
                    Color.clear.navigationTitle("Days").navigationDestination(for: Int.self) { _ in ProgramDayDetailView(session: session) }
                }
                .tabItem { Text("Program") }.tag(0)
                Text("Another screen").tabItem { Text("Other") }.tag(1)
            }
        }
    }

    private let question = "Use this order for all remaining Push A sessions?"
    private let before = ["bench_press", "seated_cable_fly", "cable_tricep_rope_pushdown"]
    private let after = ["bench_press", "cable_tricep_rope_pushdown", "seated_cable_fly"]

    private func day(_ ctx: ModelContext, _ meso: MesoBlock, _ days: Int) -> Session {
        let items = before.enumerated().map { n, id in
            SessionItem(order: n + 1, exerciseId: id, targetReps: 8, targetSets: 2, targetRIR: 2, suggestedLoad: Double(100 + n))
        }
        let s = Session(date: Calendar.current.date(byAdding: .day, value: days, to: Date())!, status: .planned, weekIndex: 1 + days / 7,
                        dayLabel: "Push A", items: items)
        s.meso = meso; ctx.insert(s); meso.sessions.append(s)
        return s
    }

    private func lifts(_ s: Session) -> [String] { s.items.sorted { $0.order < $1.order }.map(\.exerciseId) }

    private struct Screen {
        let route: Route, window: UIWindow, today: Session, later: Session?
    }

    /// The editor pushed on the first tab, with one later session of its day unless `alone`.
    private func open(alone: Bool = false) async throws -> Screen {
        let ctx = try context()
        let meso = MesoBlock(name: "Block", startDate: Date(), totalWeeks: 8)
        ctx.insert(meso)
        let today = day(ctx, meso, 0), later = alone ? nil : day(ctx, meso, 7)
        try ctx.save()
        let route = Route()
        let window = try show(Host(route: route, session: today).modelContext(ctx))
        let hostWindow = window.windowScene?.windows.first(where: \.isKeyWindow)
        window.makeKey()   // as the app's own window is: the question is presented over it
        addTeardownBlock { @MainActor in
            hostWindow?.makeKey()
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            OrderForwardQuestion.shared.makeGuard = { SeedBackupGuard() }
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true; window.rootViewController = nil
        }
        try await until("the editor") { self.barItem("Edit", in: window) != nil }
        return Screen(route: route, window: window, today: today, later: later)
    }

    private func barItem(_ label: String, in window: UIWindow) -> UIBarButtonItem? {
        func nav(_ vc: UIViewController?) -> UINavigationController? { guard let vc else { return nil }; return (vc as? UINavigationController) ?? vc.children.lazy.compactMap(nav).first }
        guard let item = nav(window.rootViewController)?.topViewController?.navigationItem else { return nil }
        let all = (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? []) + (item.leadingItemGroups + item.trailingItemGroups).flatMap(\.barButtonItems)
        return all.first { $0.accessibilityLabel == label || $0.title == label }
    }

    private func press(_ label: String, in window: UIWindow) async throws {
        try await until(label) { self.barItem(label, in: window) != nil }
        let item = barItem(label, in: window)!
        XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item, for: nil))
        try await pause()
    }

    private func pause(_ seconds: Double = 0.9) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private func shownAlert(_ window: UIWindow) -> UIAlertController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top as? UIAlertController
    }

    private func alert(_ title: String, in window: UIWindow) async throws -> UIAlertController {
        try await until(title) { self.shownAlert(window)?.title == title }
        return try XCTUnwrap(shownAlert(window))
    }

    /// An alert's button can't be activated from a unit test: run its action and close the alert, which is what the tap does.
    private func press(_ label: String, on shown: UIAlertController) async throws {
        let action = try XCTUnwrap(shown.actions.first { $0.title == label })
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = unsafeBitCast(try XCTUnwrap(action.value(forKey: "handler")) as AnyObject, to: Handler.self)
        shown.dismiss(animated: false) { handler(action) }
        try await pause()
    }

    private func answer(_ label: String, in window: UIWindow) async throws {
        let shown = try await alert(question, in: window)
        XCTAssertEqual(Set(shown.actions.compactMap(\.title)), ["Yes", "No"])
        try await press(label, on: shown)
    }

    /// What the drag does to the data: the last two lifts change places.
    private func drag(_ s: Session) async throws {
        let items = s.items.sorted { $0.order < $1.order }
        (items[1].order, items[2].order) = (items[2].order, items[1].order)
        try await pause(0.6)
    }

    private func editAndDrag(_ screen: Screen) async throws {
        try await press("Edit", in: screen.window)
        try await drag(screen.today)
        XCTAssertNil(shownAlert(screen.window), "nothing is asked while the editor is up")
    }

    private func noQuestion(_ window: UIWindow, _ message: String) async throws {
        try await pause()
        XCTAssertNil(shownAlert(window), message)
    }

    // MARK: - Each way of closing

    func test_back_asksAfterClosing_andYesCarriesTheOrder() async throws {
        let s = try await open()
        try await editAndDrag(s)
        s.route.path.removeLast()
        _ = try await alert(question, in: s.window)
        XCTAssertNil(barItem("Done", in: s.window), "asked with the editor already gone")
        try await answer("Yes", in: s.window)
        let later = try XCTUnwrap(s.later)
        try await until("the order to be applied") { self.lifts(later) == self.after }
        try await noQuestion(s.window, "asked once")
    }

    func test_back_noChangesOnlyThisSession() async throws {
        let s = try await open()
        try await editAndDrag(s)
        s.route.path.removeLast()
        try await answer("No", in: s.window)
        XCTAssertEqual(lifts(s.today), after)
        XCTAssertEqual(lifts(try XCTUnwrap(s.later)), before)
        try await noQuestion(s.window, "asked once")
    }

    func test_tabTappedAgain_asksAfterClosing() async throws {
        let s = try await open()
        try await editAndDrag(s)
        s.route.path = []
        try await answer("Yes", in: s.window)
        try await until("the order to be applied") { self.lifts(s.later!) == self.after }
    }

    func test_tabSwitch_asksOverTheOtherTab_andIsNotAskedAgainOnReturn() async throws {
        let s = try await open()
        try await editAndDrag(s)
        s.route.tab = 1
        _ = try await alert(question, in: s.window)
        XCTAssertNotNil(element("Another screen", in: s.window), "over the screen now showing")
        try await answer("No", in: s.window)
        s.route.tab = 0
        try await pause()
        if barItem("Done", in: s.window) != nil { try await press("Done", in: s.window) }
        try await noQuestion(s.window, "Done after returning: the same change")
        s.route.path = []
        try await noQuestion(s.window, "nor on closing")
        XCTAssertEqual(lifts(try XCTUnwrap(s.later)), before)
    }

    // MARK: - When not to ask

    func test_anOrderAnsweredAtDone_isNotAskedAboutAgain() async throws {
        let s = try await open()
        try await editAndDrag(s)
        try await press("Done", in: s.window)
        try await answer("No", in: s.window)
        s.route.tab = 1
        try await noQuestion(s.window, "already answered: tab")
        s.route.tab = 0
        s.route.path = []
        try await noQuestion(s.window, "already answered: pop")
    }

    func test_noQuestionWithNoLaterSession() async throws {
        let s = try await open(alone: true)
        try await editAndDrag(s)
        s.route.path = []
        try await noQuestion(s.window, "no later session of the day")
    }

    func test_noQuestionWithoutAnOrderChange() async throws {
        let s = try await open()
        try await press("Edit", in: s.window)
        s.route.tab = 1
        try await noQuestion(s.window, "nothing moved")
    }

    // MARK: - Background and backup

    func test_backgroundBeforeAnswering_leavesItTodayOnly_andDoesNotRepeat() async throws {
        let s = try await open()
        try await editAndDrag(s)
        s.route.tab = 1
        _ = try await alert(question, in: s.window)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await noQuestion(s.window, "taken down")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        s.route.tab = 0
        try await pause()
        s.route.path = []
        try await noQuestion(s.window, "not repeated")
        XCTAssertEqual(lifts(s.today), after)
        XCTAssertEqual(lifts(try XCTUnwrap(s.later)), before)
    }

    private struct NoSpace: LocalizedError { var errorDescription: String? { "No space left." } }

    private func yesWithAFailingBackup(_ s: Screen) async throws -> UIAlertController {
        OrderForwardQuestion.shared.makeGuard = { SeedBackupGuard(backup: { _ in .failure(NoSpace()) }) }
        try await editAndDrag(s)
        s.route.path = []
        try await answer("Yes", in: s.window)
        let failure = try await alert("Back up first", in: s.window)
        XCTAssertTrue(failure.message?.contains("No space left.") == true)
        XCTAssertEqual(lifts(try XCTUnwrap(s.later)), before, "nothing written without a backup")
        return failure
    }

    func test_failedBackup_showsInTheAlert_andCancelWritesNothing() async throws {
        let s = try await open()
        let failure = try await yesWithAFailingBackup(s)
        try await press("Back up now", on: failure)
        let again = try await alert("Back up first", in: s.window)
        try await press("Cancel", on: again)
        try await noQuestion(s.window, "over")
        XCTAssertEqual(lifts(try XCTUnwrap(s.later)), before)
    }

    func test_failedBackup_theTypedWordGoesOnWithout() async throws {
        let s = try await open()
        let failure = try await yesWithAFailingBackup(s)
        let proceed = try XCTUnwrap(failure.actions.first { $0.title == "Continue without backup" })
        let field = try XCTUnwrap(failure.textFields?.first)
        XCTAssertFalse(proceed.isEnabled)
        field.text = StartupGate.continueWord
        field.sendActions(for: .editingChanged)
        XCTAssertTrue(proceed.isEnabled)
        try await press("Continue without backup", on: failure)
        try await until("the order to be applied") { self.lifts(s.later!) == self.after }
    }
}
