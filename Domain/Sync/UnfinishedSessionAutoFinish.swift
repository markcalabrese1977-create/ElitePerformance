import Foundation
import SwiftData

/// Launch pass: a session left with every planned row logged or skipped, and never finished, is finished here, through the same
/// `SessionScreenViewModel.finish` the recap's Done calls, with no recap choices (readiness, Reduced and any load-override reason stand as
/// they were left).
///
/// Only on a LATER calendar day than the work: the same day, the lifter may still be in the session (or about to tap Complete), so it is
/// left in progress. "The work" is the moment the last planned row was done, which `persist` stamped on the session (`completedAt`); a
/// session without that stamp is left for the lifter to finish. The finished session keeps that stamp as its date, not the launch's.
///
/// With no set logged (every planned row skipped) `finish` skips the session instead of completing it; here there is nobody to ask.
///
/// Not a one-time migration: there is no completion flag, and a launch with nothing to finish changes nothing.
enum UnfinishedSessionAutoFinish {
    static func runIfNeeded(in context: ModelContext) {
        let finished = run(in: context)
        BackfillLog.note(finished > 0
            ? "✅ unfinished sessions: finished \(finished) left with every set logged."
            : "ℹ️ unfinished sessions: none to finish, not needed.")
    }

    /// Returns how many sessions were finished. `now` is the session clock (tests pin it).
    @discardableResult
    static func run(in context: ModelContext, now: Date = SessionScreenViewModel.clock(), calendar: Calendar = .current) -> Int {
        guard let sessions = try? context.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)])) else { return 0 }
        let today = calendar.startOfDay(for: now)
        var finished = 0
        for session in sessions where session.status == .inProgress && session.skippedAt == nil {
            guard let workEnded = session.completedAt, calendar.startOfDay(for: workEnded) < today else { continue }
            let viewModel = SessionScreenViewModel(session: session)
            guard viewModel.isSessionComplete, !viewModel.exercises.isEmpty else { continue }
            do {
                try viewModel.finish(using: context)
                if session.status == .completed { finished += 1 }
                else if session.skippedAt != nil { BackfillLog.note("ℹ️ unfinished sessions: \(session.dayLabel ?? "a session") had nothing logged, skipped.") }
            } catch {
                context.rollback()
                print("⚠️ Could not finish \(session.dayLabel ?? "session") left with every set logged: \(error)")
            }
        }
        return finished
    }
}
