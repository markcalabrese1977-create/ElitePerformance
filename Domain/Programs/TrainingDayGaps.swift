import Foundation

/// A block's rest pattern (`MesoBlock.dayGaps`): the days from each training day of the program week to the next, the last one leading to
/// the next week's first day. The ones made here add up to 7, so each day keeps its weekday; one the lifter edits (`RestoreRestDaysFlow`)
/// need not.
enum TrainingDayGaps {
    /// The gaps of a program week whose training days fall on `weekdays` (1 = Sunday), in program order. nil when they don't make one
    /// week: none, a weekday used twice, or an order that takes longer than seven days to come round.
    static func gaps(weekdays: [Int]) -> [Int]? {
        guard !weekdays.isEmpty, Set(weekdays).count == weekdays.count else { return nil }
        let gaps = weekdays.indices.map { i -> Int in
            let days = (weekdays[(i + 1) % weekdays.count] - weekdays[i] + 7) % 7
            return days == 0 ? 7 : days
        }
        return gaps.reduce(0, +) == 7 ? gaps : nil
    }

    /// For a block being created from fixed weekdays: `dates` are its sessions' days in program order, `daysPerWeek` of them to a program
    /// week. nil when the program week and the calendar week don't line up (more or fewer weekdays than training days), because the block
    /// then has no pattern that repeats.
    static func gaps(dates: [Date], daysPerWeek: Int, calendar: Calendar) -> [Int]? {
        let weekdays = dates.map { calendar.component(.weekday, from: $0) }
        guard daysPerWeek > 0, dates.count >= daysPerWeek, Set(weekdays).count == daysPerWeek else { return nil }
        return gaps(weekdays: Array(weekdays.prefix(daysPerWeek)))
    }
}
