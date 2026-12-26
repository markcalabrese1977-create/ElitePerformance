import Foundation
import SwiftData

/// One-time backfill for `MesoBlock.dayGaps` (the rest pattern), for blocks created before the field existed.
///
/// Only active blocks and blocks scheduled ahead (draft) that have none. The pattern is each training day's most common weekday over the
/// block's program weeks; sessions the lifter added and inserted deload weeks don't count. Moving a session changes its date, so an unclear
/// result is left empty rather than guessed (`Unclear`).
///
/// No date and no other field changes (not even `updatedAt`). On a store with no sessions yet (a fresh install, before a restore) it does
/// nothing and does NOT mark itself done, so it still runs after a restore.
enum TrainingDayGapsBackfill {
    static let completionKey = "trainingDayGapsBackfill.v1.completed"

    enum Unclear: String, Error {
        case tooFewWeeks = "fewer than two full program weeks"
        case noCommonWeekday = "a training day has no single most common weekday"
        case sharedWeekday = "two training days share a weekday"
        case notOneWeek = "the training days are not in one week's order"
        case noWholeWeeks = "fewer than two whole weeks follow the pattern"
    }

    static func recover(_ block: MesoBlock, calendar: Calendar = .current) -> Result<[Int], Unclear> {
        let program = block.sessions.filter { $0.programIndex != nil && $0.insertedDeload != true }
        let byWeek = Dictionary(grouping: program, by: \.weekIndex).values.map { week in
            week.sorted { ($0.programIndex ?? 0, $0.date) < ($1.programIndex ?? 0, $1.date) }.map { calendar.component(.weekday, from: $0.date) }
        }
        // A week that lost a session would put its days in the wrong slots: only weeks of the usual length count.
        let lengths = Dictionary(grouping: byWeek, by: \.count).mapValues(\.count)
        guard let days = lengths.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key else { return .failure(.tooFewWeeks) }
        let weeks = byWeek.filter { $0.count == days }
        guard weeks.count >= 2 else { return .failure(.tooFewWeeks) }

        var pattern: [Int] = []
        for day in 0..<days {
            let counts = Dictionary(grouping: weeks.map { $0[day] }, by: { $0 }).mapValues(\.count)
            let top = counts.values.max() ?? 0, most = counts.filter { $0.value == top }.keys
            guard most.count == 1, let weekday = most.first else { return .failure(.noCommonWeekday) }
            pattern.append(weekday)
        }
        guard Set(pattern).count == days else { return .failure(.sharedWeekday) }
        guard let gaps = TrainingDayGaps.gaps(weekdays: pattern) else { return .failure(.notOneWeek) }
        guard weeks.filter({ $0 == pattern }).count >= 2 else { return .failure(.noWholeWeeks) }
        return .success(gaps)
    }

    static func runIfNeeded(in context: ModelContext) {
        if UserDefaults.standard.bool(forKey: completionKey) {
            BackfillLog.note("not needed")
            return
        }
        guard let blocks = try? context.fetch(FetchDescriptor<MesoBlock>()),
              let sessions = try? context.fetchCount(FetchDescriptor<Session>()) else {
            BackfillLog.note("⚠️ rest pattern: could not read the blocks.")
            return
        }
        guard sessions > 0 else {
            BackfillLog.note("ℹ️ rest pattern: no sessions yet, will run once there are.")
            return
        }

        var written: [MesoBlock] = [], results: [String] = []
        for block in blocks where block.status != .archived && block.dayGaps == nil {
            switch recover(block) {
            case .success(let gaps):
                block.dayGaps = gaps
                written.append(block)
                results.append("\(block.name) \(gaps)")
            case .failure(let why):
                results.append("\(block.name) left empty (\(why.rawValue))")
            }
        }
        do {
            if !written.isEmpty { try context.save() }
            UserDefaults.standard.set(true, forKey: completionKey)
            BackfillLog.note(results.isEmpty ? "ℹ️ rest pattern: nothing to recover." : "✅ rest pattern: \(results.joined(separator: "; ")).")
        } catch {
            for block in written { block.dayGaps = nil }
            BackfillLog.note("⚠️ rest pattern: save failed: \(error)")
        }
    }
}
