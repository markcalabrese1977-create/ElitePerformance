// Domain/Analytics/TrainingWeek.swift
import Foundation

/// THE definition of a week, for every screen that shows weekly figures.
///
/// In a block, a week is a meso week: one rotation of the block, as its sessions are numbered from its start (`Session.weekIndex`);
/// on a Flexible block, one pass through the program days. Calendar (Monday) weeks are only for training that is in no block.
///
/// A meso week is COMPLETE once nothing in it is left to do:
/// - every session of it is completed or skipped, or the block is finished; else
/// - Fixed days: a later week has been trained, or every session still open is dated before today;
/// - Flexible: a later week has been completed in full (a date says nothing on a Flexible block).
/// The week IN PROGRESS is the first week of a running block that is not complete.
enum TrainingWeek {

    struct Slot {
        let week: Int
        /// The planned day, else the session's date.
        let date: Date
        /// Completed or skipped: nothing left to do.
        let isResolved: Bool
        let isPerformed: Bool
        /// Added by the lifter outside the program: on a Flexible block it is no part of a pass.
        let isAdded: Bool

        init(week: Int, date: Date, isResolved: Bool, isPerformed: Bool, isAdded: Bool) {
            self.week = week; self.date = date; self.isResolved = isResolved; self.isPerformed = isPerformed; self.isAdded = isAdded
        }
    }

    static func complete(_ slots: [Slot], flexible: Bool, blockFinished: Bool, asOf: Date, calendar: Calendar = .current) -> Set<Int> {
        let program = flexible ? slots.filter { !$0.isAdded } : slots
        let byWeek = Dictionary(grouping: program, by: \.week)
        if blockFinished { return Set(slots.map(\.week)) }
        let resolved = Set(byWeek.filter { $0.value.allSatisfy(\.isResolved) }.keys)
        let today = calendar.startOfDay(for: asOf)
        let lastTrained = program.filter(\.isPerformed).map(\.week).max() ?? 0
        let lastResolved = resolved.max() ?? 0
        return Set(byWeek.filter { week, all in
            if resolved.contains(week) { return true }
            if flexible { return week < lastResolved }
            return week < lastTrained || all.filter { !$0.isResolved }.allSatisfy { $0.date < today }
        }.keys)
    }

    /// The week in progress: the first week that is not complete. nil when every week is.
    static func inProgress(_ slots: [Slot], flexible: Bool, blockFinished: Bool, asOf: Date, calendar: Calendar = .current) -> Int? {
        let done = complete(slots, flexible: flexible, blockFinished: blockFinished, asOf: asOf, calendar: calendar)
        return Set(slots.filter { !(flexible && $0.isAdded) }.map(\.week)).subtracting(done).min()
    }
}
