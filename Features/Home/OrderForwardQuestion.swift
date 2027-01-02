import Combine
import SwiftData
import SwiftUI
import UIKit

/// The order question asked after the day editor has closed on a change it had not asked about, over whatever screen is showing.
/// Presented by UIKit from the top of the window: the screen that raised it is gone, and a tab switch leaves none of ours up.
@MainActor
final class OrderForwardQuestion {
    static let shared = OrderForwardQuestion()

    static func title(_ dayLabel: String) -> String { "Use this order for all remaining \(dayLabel) sessions?" }

    /// The same verified backup every forward write takes.
    var makeGuard: () -> SeedBackupGuard = { SeedBackupGuard() }

    /// The question while it is unanswered, and the backup failure raised by a Yes.
    private var question: UIAlertController?
    private var failure: UIAlertController?
    private var guardian: SeedBackupGuard?
    private var failureWatch: AnyCancellable?
    private var backgroundWatch: AnyCancellable?

    private init() {
        // Left unanswered in the background: the change stays today's and is not asked about again.
        backgroundWatch = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.drop() } }
    }

    private func drop() {
        question?.dismiss(animated: false)
        question = nil
    }

    func ask(about session: Session, dayLabel: String, in context: ModelContext) {
        drop()
        let alert = UIAlertController(title: Self.title(dayLabel), message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "No", style: .cancel) { [weak self] _ in self?.question = nil })
        alert.addAction(UIAlertAction(title: "Yes", style: .default) { [weak self] _ in
            self?.question = nil
            self?.apply(from: session, in: context)
        })
        question = alert
        present(alert) { [weak self] in self?.question === alert }
    }

    /// Order only, and nothing is written until the backup exists.
    private func apply(from session: Session, in context: ModelContext) {
        let guardian = makeGuard()
        self.guardian = guardian
        failureWatch = guardian.$failure.sink { [weak self] message in
            if let message { self?.show(message) }
        }
        guardian.run(container: context.container) {
            guard session.isLive else { return }
            ProgramPlanPropagationService.applyOrderForward(from: session)
            do { try context.save() } catch { print("⚠️ Failed to apply the order to future sessions: \(error)") }
        }
    }

    /// The guard's three ways on, as an alert: back up again, go on without one by typing the word, or leave it.
    private func show(_ message: String) {
        let alert = UIAlertController(title: "Back up first",
                                      message: "\(message)\n\nTo go on without a backup, type \(StartupGate.continueWord).",
                                      preferredStyle: .alert)
        let proceed = UIAlertAction(title: "Continue without backup", style: .destructive) { [weak self, weak alert] _ in
            self?.guardian?.continueWithoutBackup(typed: alert?.textFields?.first?.text ?? "")
        }
        proceed.isEnabled = false
        alert.addTextField { field in
            field.placeholder = StartupGate.continueWord
            field.autocapitalizationType = .allCharacters
            field.autocorrectionType = .no
            field.addAction(UIAction { [weak field] _ in
                proceed.isEnabled = StartupGate.acceptsContinue(typed: field?.text ?? "")
            }, for: .editingChanged)
        }
        alert.addAction(UIAlertAction(title: "Back up now", style: .default) { [weak self] _ in self?.guardian?.retry() })
        alert.addAction(proceed)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.guardian?.cancel() })
        failure = alert
        present(alert) { [weak self] in self?.failure === alert }
    }

    /// On the next turn, and not while the screen underneath is still changing or holds an alert of its own.
    private func present(_ alert: UIAlertController, after delay: TimeInterval = 0, while wanted: @escaping () -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard wanted() else { return }
            let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
            var top = window?.rootViewController
            while let next = top?.presentedViewController { top = next }
            guard let top, !(top is UIAlertController), !top.isBeingDismissed, !top.isBeingPresented else {
                self?.present(alert, after: 0.3, while: wanted)
                return
            }
            top.present(alert, animated: true)
        }
    }
}
