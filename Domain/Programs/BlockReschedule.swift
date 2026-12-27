import Foundation
import SwiftData

/// Moving a block's remaining sessions together: a plan for the preview (nothing is written), then `apply`, which plans again, writes,
/// verifies and saves once, or puts every date back.
///
/// Only dates change (`date`, and `plannedDate` when it was set), and the block's rest pattern and back-to-back switch when the lifter edited them. Week numbers, program order, loads, exercises and logged work stay as they are.
/// Only unstarted sessions move: planned, not skipped, nothing logged.
enum BlockReschedule {

    struct Move {
        let session: Session
        let oldDate: Date
        let newDate: Date
        var changes: Bool { oldDate != newDate }
    }

    /// Days in a row with a session, first to last.
    struct Run: Equatable {
        let days: Int
        let first: Date
        let last: Date
    }

    enum Refusal: Equatable {
        /// The session is done, started, skipped or in no block.
        case notMovable
        /// Not a move to a later day.
        case notLater
        /// The session would still be before today.
        case targetInPast
        /// A session would land on or after the day the next block starts, where that block takes over.
        case nextBlockStarts(day: Date, start: Date)
        /// A session would land on a day held by one that doesn't move.
        case dayTaken(day: Date, occupant: String)
        /// The block has no stored rest pattern, or its sessions don't fit it.
        case noPattern
        /// No unstarted program session is left.
        case nothingLeft
    }

    enum RescheduleError: Error, Equatable {
        case refused(Refusal)
        case nothingToChange
        case planStale
        case verificationFailed([String])
        case saveFailed(String)
    }

    enum Kind {
        case shift(Session, days: Int)
        /// `gaps`: the pattern to lay out and store; nil lays out the stored one. `keepsHalvesApart`, `style`: the switch and the schedule
        /// style as edited; nil leaves them.
        case restore(MesoBlock, gaps: [Int]?, keepsHalvesApart: Bool?, style: ScheduleStyle?)
        /// The sessions after this one, laid out from its day.
        case follow(Session)
    }

    struct Plan {
        let kind: Kind
        let meso: MesoBlock?
        let now: Date
        /// Every session the plan places, in order, the ones that keep their date included.
        let moves: [Move]
        let refusal: Refusal?
        let endBefore: Date?
        let endAfter: Date?
        let longestRunBefore: Run?
        let longestRunAfter: Run?
        /// The rest pattern the plan stores on the block; nil when the block keeps the one it has.
        var pattern: [Int]? = nil
        /// The switch as the plan stores it on the block; nil when the block keeps the one it has.
        var keepsHalvesApart: Bool? = nil
        /// The schedule style the plan stores on the block; nil when the block keeps the one it has.
        var style: ScheduleStyle? = nil
        /// Going back to Fixed days with a block waiting to start: the day it was to start, which would end this one by date.
        var scheduledStart: Date? = nil

        var changes: [Move] { moves.filter(\.changes) }
        var isApplicable: Bool { refusal == nil && (!changes.isEmpty || pattern != nil || keepsHalvesApart != nil || style != nil) }
    }

    // MARK: Plan (no writes)

    /// Moves `session` and every later unstarted session of its block `days` days later, so the gaps between them stay.
    static func planShift(_ session: Session, days: Int, context: ModelContext, now: Date = Date(), calendar: Calendar = .current) -> Plan {
        func refused(_ r: Refusal) -> Plan { plan(.shift(session, days: days), session.meso, [], refusal: r, context: context, now: now, calendar: calendar) }
        guard let meso = session.meso, isUnstarted(session) else { return refused(.notMovable) }
        guard days > 0 else { return refused(.notLater) }
        let from = calendar.startOfDay(for: session.date)
        let moves = meso.sessions
            .filter { isUnstarted($0) && ($0 === session || calendar.startOfDay(for: $0.date) >= from) }
            .sorted(by: dateOrder)
            .map { Move(session: $0, oldDate: $0.date, newDate: calendar.date(byAdding: .day, value: days, to: $0.date) ?? $0.date) }
        return plan(.shift(session, days: days), meso, moves, refusal: nil, context: context, now: now, calendar: calendar)
    }

    static func isUnstarted(_ s: Session) -> Bool { s.skippedAt == nil && SessionEditSafety.isSafeToModify(s) }

    static func dateOrder(_ a: Session, _ b: Session) -> Bool { (a.date, a.programIndex ?? Int.max) < (b.date, b.programIndex ?? Int.max) }

    /// Every session but `moving` that holds its day: any block, any status. A skipped one takes no day.
    static func standing(besides moving: [Session], context: ModelContext) -> [Session] {
        let ids = Set(moving.map(\.persistentModelID))
        return ((try? context.fetch(FetchDescriptor<Session>())) ?? []).filter { !ids.contains($0.persistentModelID) && $0.skippedAt == nil }
    }

    /// The checks every plan goes through, and its preview figures.
    static func plan(_ kind: Kind, _ meso: MesoBlock?, _ moves: [Move], refusal: Refusal?, context: ModelContext, now: Date, calendar: Calendar,
                     style: ScheduleStyle? = nil) -> Plan {
        guard refusal == nil, let meso else {
            return Plan(kind: kind, meso: meso, now: now, moves: [], refusal: refusal ?? .notMovable, endBefore: nil, endAfter: nil, longestRunBefore: nil, longestRunAfter: nil)
        }
        let changes = moves.filter(\.changes)
        let newDates = Dictionary(uniqueKeysWithValues: moves.map { ($0.session.persistentModelID, $0.newDate) })
        return Plan(kind: kind, meso: meso, now: now, moves: moves, refusal: check(changes, flexible: (style ?? meso.style) == .flexible, context: context, now: now, calendar: calendar),
                    endBefore: meso.sessions.map(\.date).max(),
                    endAfter: meso.sessions.map { newDates[$0.persistentModelID] ?? $0.date }.max(),
                    longestRunBefore: longestRun(in: meso, dates: [:], now: now, calendar: calendar),
                    longestRunAfter: longestRun(in: meso, dates: newDates, now: now, calendar: calendar))
    }

    private static func check(_ changes: [Move], flexible: Bool, context: ModelContext, now: Date, calendar: Calendar) -> Refusal? {
        let today = calendar.startOfDay(for: now)
        if changes.contains(where: { calendar.startOfDay(for: $0.newDate) < today }) { return .targetInPast }
        // A Flexible block's dates are only the earliest expected, and a waiting block doesn't cut them off.
        if !flexible, let start = nextBlockStart(context: context, now: now, calendar: calendar),
           let late = changes.filter({ calendar.startOfDay(for: $0.newDate) >= start }).min(by: { $0.newDate < $1.newDate }) {
            return .nextBlockStarts(day: late.newDate, start: start)
        }
        let held = Dictionary(standing(besides: changes.map(\.session), context: context).map { (calendar.startOfDay(for: $0.date), $0) }, uniquingKeysWith: { a, _ in a })
        for m in changes {
            if let other = held[calendar.startOfDay(for: m.newDate)] { return .dayTaken(day: m.newDate, occupant: other.dayLabel ?? "a session") }
        }
        return nil
    }

    /// The day the next block starts: a block waiting to start, or a start date set for the next meso that hasn't passed.
    static func nextBlockStart(context: ModelContext, now: Date, calendar: Calendar) -> Date? {
        let draft = ScheduledBlockService.draft(in: context).map { calendar.startOfDay(for: $0.startDate) }
        let set = MesoLifecycle.scheduledStartDate.map { calendar.startOfDay(for: $0) }.flatMap { $0 >= calendar.startOfDay(for: now) ? $0 : nil }
        return [draft, set].compactMap { $0 }.min()
    }

    /// The most days in a row that have a session of `meso`, counting only runs that reach today or later. Past days count when they were
    /// trained: a run under way carries on into the plan, a missed day breaks it.
    static func longestRun(in meso: MesoBlock, dates: [PersistentIdentifier: Date], now: Date, calendar: Calendar) -> Run? {
        let today = calendar.startOfDay(for: now)
        let days = Set(meso.sessions.filter { $0.skippedAt == nil }.compactMap { s -> Date? in
            let day = calendar.startOfDay(for: dates[s.persistentModelID] ?? s.date)
            return day >= today || s.status == .completed ? day : nil
        }).sorted()
        var best: Run?, first: Date?, previous: Date?, length = 0
        for day in days {
            if let p = previous, calendar.dateComponents([.day], from: p, to: day).day == 1 { length += 1 } else { first = day; length = 1 }
            previous = day
            if day >= today, length > (best?.days ?? 0), let first { best = Run(days: length, first: first, last: day) }
        }
        return best
    }

    // MARK: Apply

    private struct ForcedSaveFailure: Error {}

    private static func replan(_ p: Plan, context: ModelContext, calendar: Calendar) -> Plan {
        switch p.kind {
        case .shift(let session, let days): return planShift(session, days: days, context: context, now: p.now, calendar: calendar)
        case .restore(let meso, let gaps, let apart, let style): return planRestore(meso, gaps: gaps, keepsHalvesApart: apart, style: style, context: context, now: p.now, calendar: calendar)
        case .follow(let session): return planFollow(session, context: context, now: p.now, calendar: calendar)
        }
    }

    /// Writes the plan if the block still gives the same one. Returns how many sessions moved.
    @discardableResult
    static func apply(_ plan: Plan, in context: ModelContext, calendar: Calendar = .current,
                      hooks: SessionItemEditService.ApplyHooks = .init()) throws -> Int {
        if let r = plan.refusal { throw RescheduleError.refused(r) }
        let priorAutosave = context.autosaveEnabled
        context.autosaveEnabled = false
        defer { context.autosaveEnabled = priorAutosave }

        let live = replan(plan, context: context, calendar: calendar)
        if let r = live.refusal { throw RescheduleError.refused(r) }
        guard live.moves.map({ $0.session.persistentModelID }) == plan.moves.map({ $0.session.persistentModelID }),
              live.moves.map(\.oldDate) == plan.moves.map(\.oldDate), live.moves.map(\.newDate) == plan.moves.map(\.newDate),
              live.pattern == plan.pattern, live.keepsHalvesApart == plan.keepsHalvesApart, live.style == plan.style, live.scheduledStart == plan.scheduledStart
        else { throw RescheduleError.planStale }
        let changes = live.changes
        guard live.isApplicable, let meso = live.meso else { throw RescheduleError.nothingToChange }
        // Edits already pending belong to someone else: save them first, so a rollback undoes only this.
        if context.hasChanges { try context.save() }

        // What each lift's result carries forward to must not change (unless the sessions were out of program order, which this puts right).
        let sources = meso.sessions.flatMap { s in s.items.map { (session: s, item: $0) } }
        func chains() -> [PersistentIdentifier?] {
            let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
            return sources.map { PlanMemoryEngine.nextTargetItem(for: $0.item, after: $0.session, in: all)?.persistentModelID }
        }
        // A change of style changes what order means, so it is not compared then.
        let keepsOrder = live.style == nil && zip(live.moves, live.moves.dropFirst()).allSatisfy { $0.oldDate <= $1.oldDate }
        let chainsBefore = keepsOrder ? chains() : []

        let before = changes.map { (session: $0.session, date: $0.session.date, planned: $0.session.plannedDate) }
        let patternBefore = meso.dayGaps
        let switchBefore = meso.noBackToBackHalves
        let styleBefore = meso.scheduleStyle
        func putBack() {
            meso.dayGaps = patternBefore
            meso.noBackToBackHalves = switchBefore
            meso.scheduleStyle = styleBefore
            for b in before { b.session.date = b.date; b.session.plannedDate = b.planned }
            context.rollback()
        }
        if let pattern = live.pattern { meso.dayGaps = pattern }
        if let apart = live.keepsHalvesApart { meso.noBackToBackHalves = apart ? true : nil }
        if let style = live.style { meso.scheduleStyle = style == .flexible ? style.rawValue : nil }
        for m in changes {
            m.session.date = m.newDate
            if m.session.plannedDate != nil { m.session.plannedDate = m.newDate }       // unknown stays unknown
        }

        var problems: [String] = []
        let held = Dictionary(grouping: standing(besides: [], context: context), by: { calendar.startOfDay(for: $0.date) })
        for m in changes where (held[calendar.startOfDay(for: m.newDate)] ?? []).contains(where: { s in s !== m.session && !changes.contains { $0.session === s } }) {
            problems.append("two sessions on \(m.newDate)")
        }
        if keepsOrder, chains() != chainsBefore { problems.append("a carry-forward chain changed") }
        if hooks.forceVerificationFailure { problems.append("forced verification failure (test hook)") }
        guard problems.isEmpty else { putBack(); throw RescheduleError.verificationFailed(problems) }
        do {
            if hooks.forceSaveFailure { throw ForcedSaveFailure() }
            try context.save()
        } catch {
            putBack()
            throw RescheduleError.saveFailed("\(error)")
        }
        return changes.count
    }
}
