import Foundation
import SwiftData

/// Launch pass: deletes `SessionHistoryExercise` rows that no history row holds.
///
/// Such rows were left by finishing a session again before the old rows were deleted on the rewrite: replacing
/// `SessionHistory.exercises` detached them, and the cascade only fires when a history row itself is deleted, so they stayed
/// with no parent. Nothing reads them (every reader and the exporter go through a history row), and a restore does not reach
/// them either. The relationship has no inverse, so "no parent" is worked out here: every row minus the rows the history rows hold.
///
/// It holds (deletes nothing) when either fetch throws, or when history rows exist but none of them holds an exercise row:
/// that is not a state the app writes, so it is read as a store this pass cannot judge rather than as a store full of leftovers.
///
/// Not a one-time migration: there is no completion flag, and a launch with nothing to delete changes nothing.
enum SessionHistoryExerciseOrphanCleanup {
    enum Outcome: Equatable {
        case deleted(Int)
        case notNeeded
        case held(String)
        /// The deletes were made but the save threw; they stay pending on the context.
        case saveFailed(String)
    }

    static func runIfNeeded(in context: ModelContext) {
        switch run(in: context) {
        case .deleted(let n): BackfillLog.note("✅ history-exercise rows with no history row: deleted \(n).")
        case .notNeeded: BackfillLog.note("ℹ️ history-exercise rows with no history row: none, not needed.")
        case .held(let why): BackfillLog.note("⚠️ history-exercise rows with no history row: held, deleted nothing (\(why)).")
        case .saveFailed(let why): BackfillLog.note("⚠️ history-exercise rows with no history row: the save failed, left pending (\(why)).")
        }
    }

    /// The two fetches and the save are parameters so a failed fetch and a failed save can be tested; the app uses the defaults.
    @discardableResult
    static func run(
        in context: ModelContext,
        fetchHistories: (ModelContext) throws -> [SessionHistory] = { try $0.fetch(FetchDescriptor<SessionHistory>()) },
        fetchRows: (ModelContext) throws -> [SessionHistoryExercise] = { try $0.fetch(FetchDescriptor<SessionHistoryExercise>()) },
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) -> Outcome {
        let histories: [SessionHistory]
        do { histories = try fetchHistories(context) } catch { return .held("could not read history: \(error)") }

        let attached = Set(histories.flatMap { $0.exercises.map(\.persistentModelID) })
        if !histories.isEmpty && attached.isEmpty {
            return .held("\(histories.count) history rows hold no exercise rows")
        }

        let rows: [SessionHistoryExercise]
        do { rows = try fetchRows(context) } catch { return .held("could not read history-exercise rows: \(error)") }

        let unattached = rows.filter { !attached.contains($0.persistentModelID) }
        guard !unattached.isEmpty else { return .notNeeded }
        for row in unattached { context.delete(row) }
        do {
            try save(context)
        } catch {
            // No rollback: the pending deletes are only rows no history row holds, so a later save on this context writing them is
            // harmless, and a rollback at launch is the riskier act (see the notes in SessionItemEditService and BackupSnapshotImporter).
            return .saveFailed("\(error)")
        }
        return .deleted(unattached.count)
    }
}
