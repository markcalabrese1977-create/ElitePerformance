// Domain/Programs/ScheduledBlockService.swift
import Foundation
import SwiftData

/// A block seeded ahead of its start: a `MesoBlock` in status `.draft` whose `startDate` is in the future.
///
/// While it waits, the current block runs normally. Every reader of "the active block" filters on `.active`, so the draft is invisible to
/// Today, coaching, carry-forward, verdicts, placeholder refresh and the launch passes; only the Program tab lists it (and lets the
/// lifter edit it). On its start day `activateIfDue` makes it the active block (see there). No schema change: `.draft` already exists,
/// nothing else reads it, and an older build that restores a backup holding one simply does not show the block.
enum ScheduledBlockService {

    /// The block waiting to start, if any (a maintenance block is never scheduled this way).
    static func draft(in context: ModelContext) -> MesoBlock? {
        let blocks = (try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []
        return blocks.filter { $0.status == .draft && !$0.isMaintenance && !$0.sessions.isEmpty }
            .min { $0.startDate < $1.startDate }
    }

    /// The start day of the block waiting to start, read from the sessions already in hand (nil when none waits).
    static func scheduledStart(in sessions: [Session], calendar: Calendar = .current) -> Date? {
        sessions.compactMap { $0.meso }
            .filter { $0.status == .draft && !$0.isMaintenance }
            .map { calendar.startOfDay(for: $0.startDate) }.min()
    }

    /// Today's one line while a due block waits for a Flexible block to be finished; nil when none does.
    static func todayLine(in sessions: [Session], calendar: Calendar = .current, now: Date = Date()) -> String? {
        let blocks = sessions.compactMap(\.meso)
        guard let d = blocks.filter({ $0.status == .draft && !$0.isMaintenance && calendar.startOfDay(for: $0.startDate) <= calendar.startOfDay(for: now) })
            .min(by: { $0.startDate < $1.startDate }) else { return nil }
        var seen = Set<PersistentIdentifier>()
        let left = blocks.filter { $0.status == .active && seen.insert($0.persistentModelID).inserted }.flatMap(ProgramOrder.unfinished).count
        guard left > 0 else { return nil }
        return "\(d.name) is waiting: \(left) session\(left == 1 ? "" : "s") left in your current block."
    }

    /// True for a session activation will delete: the active block's (an active maintenance block's too) planned, unlogged session on or after the scheduled start. Lists
    /// hide these (the scheduled block's sessions stand in their place), so the same day never shows twice and an edit is never made to
    /// a session that is about to go. The same rule as `activateIfDue`'s deletion.
    static func isReplaced(_ session: Session, scheduledStart: Date?, calendar: Calendar = .current) -> Bool {
        // A Flexible block's sessions are never replaced by date: the scheduled block waits until it is finished or ended.
        guard let start = scheduledStart, let meso = session.meso, meso.status == .active, meso.style != .flexible else { return false }
        return session.status == .planned && !SessionEditSafety.hasLoggedData(session) && calendar.startOfDay(for: session.date) >= start
    }

    /// "Heavy / Moderate Wave (starts Fri, Dec 11)": what the replace and next-block flows name when they refuse.
    static func description(of block: MesoBlock) -> String {
        "\(block.name) (starts \(block.startDate.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())))"
    }

    /// The refusal the normal replace / next-block flows give while a draft exists, nil when none does.
    static func refusalMessage(in context: ModelContext) -> String? {
        guard let d = draft(in: context) else { return nil }
        return "A scheduled block is waiting: \(description(of: d)). Open the Program tab and discard it, or let it start, before replacing the program. Nothing was changed."
    }

    /// Deletes a draft with its sessions (nothing in a draft has been done). Completed or logged sessions are never deleted; a draft
    /// holding one is left alone.
    @discardableResult
    static func discard(_ block: MesoBlock, context: ModelContext) -> Bool {
        guard block.status == .draft else { return false }
        guard !block.sessions.contains(where: { $0.status != .planned || SessionEditSafety.hasLoggedData($0) }) else { return false }
        for s in block.sessions { context.delete(s) }
        context.delete(block)
        try? context.save()
        SessionItemEditService.pruneSkipRecords(in: context)
        return true
    }

    // MARK: - Activation

    struct Activation: Equatable {
        enum Outcome: Equatable { case none, activated, waiting, failed }
        let outcome: Outcome
        /// One line for the lifter: what started and what was skipped, or what is holding the start back.
        let notice: String?
        static let none = Activation(outcome: .none, notice: nil)
    }

    /// What the Program tab says about when the scheduled block starts.
    static func startRule(for draft: MesoBlock, waitsFor current: MesoBlock?) -> String {
        let day = draft.startDate.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        if current?.style == .flexible {
            return "Starts \(day), or once your current block is finished if that is later. Nothing in your current block is skipped or removed by date."
        }
        return "Starts \(day). Your current block runs until then"
    }

    /// What the lifter confirms before ending a Flexible block to start the scheduled one.
    static let endCurrentMessage = "Its sessions not yet done are marked skipped. Nothing is deleted, and History doesn't change."

    /// True when a due block is held back only by the unfinished sessions of a Flexible block, so the lifter may end that block.
    static func canEndCurrent(in context: ModelContext, calendar: Calendar = .current, now: Date = Date()) -> Bool {
        guard let d = draft(in: context), calendar.startOfDay(for: d.startDate) <= calendar.startOfDay(for: now) else { return false }
        let active = ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []).filter { $0.status == .active }
        let left = active.flatMap(ProgramOrder.unfinished)
        // Offered with a session started too: the tap then says to finish or skip it (`hasStartedSession`).
        return !left.isEmpty
    }

    static let startedRefusal = "Finish your session in progress first: log or skip its remaining sets."

    struct StartedSessionError: LocalizedError {
        var errorDescription: String? { ScheduledBlockService.startedRefusal }
    }

    /// True when a session that a load from `day` would end is started: one of an active block, or a block-less one from `day` on.
    static func hasStartedSession(in context: ModelContext, from day: Date = Date(), calendar: Calendar = .current) -> Bool {
        let start = calendar.startOfDay(for: day)
        return ((try? context.fetch(FetchDescriptor<Session>())) ?? []).contains { s in
            isStarted(s) && (s.meso?.status == .active || (s.meso == nil && calendar.startOfDay(for: s.date) >= start))
        }
    }

    /// In progress or with something logged, and neither finished nor skipped.
    static func isStarted(_ s: Session) -> Bool {
        s.status != .completed && s.skippedAt == nil && (s.status == .inProgress || SessionEditSafety.hasLoggedData(s))
    }

    /// Makes a due draft (start day today or earlier) the active block. Idempotent: with no due draft it does nothing.
    ///
    /// A Flexible block is not ended by a date. The draft waits (`.waiting`) while a program session of it is still to do, unless the
    /// lifter ends it (`endingCurrent`). Ending or finishing it skips what is left and deletes nothing; a draft that had to wait past
    /// its date moves on by whole weeks, so its weekdays stay.
    ///
    /// 1. Sessions of the current block dated before the start that are still planned and unlogged are skipped (`skippedAt`), one
    ///    line says so; a session that is started or has logged sets holds the start back instead (`.waiting`, nothing changed).
    /// 2. The planned, unlogged sessions of the block(s) being archived (an active maintenance block included, and only those) dated on or after the start are deleted.
    /// 3. The current block is archived and the draft becomes the active block.
    /// 4. Opening loads are re-sized from the latest data (hand-edited items and anything logged keep their numbers).
    /// 1-4 are one transaction: one save. If it fails everything is put back and the outcome is `.failed` (the draft stays due, the next
    /// call retries). Pending edits already in the context are saved first (a failing save of those is `.failed` too, nothing changed).
    /// 5. Only after the save: the app's active-start bookkeeping moves to the start day, and the notice is written.
    @discardableResult
    static func activateIfDue(context: ModelContext, calendar: Calendar = .current, now: Date = Date(), endingCurrent: Bool = false) -> Activation {
        guard let d = draft(in: context) else { return .none }
        var startDay = calendar.startOfDay(for: d.startDate)
        guard startDay <= calendar.startOfDay(for: now) else { return .none }

        let blocks = (try? context.fetch(FetchDescriptor<MesoBlock>())) ?? []
        let activeBlocks = blocks.filter { $0.status == .active }
        let sessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        let draftIDs = Set(d.sessions.map(\.persistentModelID))
        let activeIDs = Set(activeBlocks.map(\.persistentModelID))
        func day(_ s: Session) -> Date { calendar.startOfDay(for: s.date) }

        // Sessions that belong to what is being replaced: the active blocks' own, a maintenance block's included (an active maintenance
        // block is archived below like any other, so its sessions are handled the same way). A meso-less session and any
        // already-archived block's (maintenance or not) are never skipped, deleted or counted.
        let mine = sessions.filter { s in
            guard !draftIDs.contains(s.persistentModelID), let m = s.meso else { return false }
            return activeIDs.contains(m.persistentModelID)
        }
        let flexible = activeBlocks.contains { $0.style == .flexible }
        let unfinishedBefore = mine.filter { $0.status != .completed && $0.skippedAt == nil && (flexible || day($0) < startDay) }
        let heldBack = flexible ? mine.filter(isStarted)
            : unfinishedBefore.filter { !($0.status == .planned && SessionEditSafety.isSafeToModify($0)) }
                + mine.filter { day($0) >= startDay && ($0.status == .inProgress || ($0.status == .planned && SessionEditSafety.hasLoggedData($0))) }
        if let first = heldBack.sorted(by: { $0.date < $1.date }).first {
            let f = Date.FormatStyle(date: .abbreviated, time: .omitted)
            try? saveContext(context)     // the caller's pending edits are saved; nothing of activation's is changed
            return Activation(outcome: .waiting, notice: endingCurrent ? startedRefusal : "\(d.name) can't start yet: the \(first.dayLabel ?? "session") on \(first.date.formatted(f)) is started or has logged sets. Finish it and the new block starts.")
        }

        let left = activeBlocks.flatMap(ProgramOrder.unfinished)
        if !left.isEmpty && !endingCurrent {
            try? saveContext(context)
            return Activation(outcome: .waiting, notice: "\(d.name) is waiting: your current block still has \(left.count) session\(left.count == 1 ? "" : "s") to do. It starts when \(left.count == 1 ? "it is" : "they are") done, or end the block to start it now.")
        }

        // Activation is going ahead: first save whatever is already pending (the caller's own edits), so the single save below
        // holds only activation's changes and a rollback on its failure can never discard anyone else's.
        do { try saveContext(context) } catch {
            return Activation(outcome: .failed, notice: "\(d.name) couldn't start because your data couldn't be saved. Nothing was changed; it will try again.")
        }

        let toSkip = unfinishedBefore
        let toDelete = flexible ? [] : mine.filter { $0.status == .planned && !SessionEditSafety.hasLoggedData($0) && day($0) >= startDay }
        // Held past its date by a Flexible block (ended now, or finished on or after that date): move on by whole weeks, so it
        // doesn't arrive with sessions already behind it.
        let held = flexible && (endingCurrent || mine.contains { $0.status == .completed && calendar.startOfDay(for: $0.completedAt ?? $0.date) >= startDay })
        let late = calendar.dateComponents([.day], from: startDay, to: calendar.startOfDay(for: now)).day ?? 0
        let shift = held ? (late + 6) / 7 * 7 : 0
        let previous = PreviousBlock.resolve(excluding: d, in: context)
        // What the opening-load sizing will edit, so a failed save can put it back (rollback() does not revert property edits).
        let loadsBefore = d.sessions.flatMap(\.items).map { ($0, $0.suggestedLoad, $0.plannedLoadsBySet, $0.sizedRecordData) }

        // Every store change, in memory, then ONE save. Nothing outside the store (bookkeeping, notice) is written before it succeeds.
        let draftsBefore = toSkip.flatMap(\.items).map { ($0, $0.setDrafts) }
        for s in toSkip { s.skippedAt = now; s.clearSetDrafts() }
        for s in toDelete { context.delete(s) }
        let datesBefore = shift == 0 ? [] : d.sessions.map { ($0, $0.date, $0.plannedDate) }
        let draftStart = d.startDate
        if shift > 0 {
            func moved(_ date: Date) -> Date { calendar.date(byAdding: .day, value: shift, to: date) ?? date }
            for (s, date, planned) in datesBefore { s.date = moved(date); s.plannedDate = planned.map(moved) }
            d.startDate = moved(draftStart)
            startDay = calendar.startOfDay(for: d.startDate)
        }
        for b in activeBlocks { b.status = .archived }
        d.status = .active
        if d.name == PreparedWaveProgram.name {
            PreparedProgramSeeder.sizeOpeningLoads(of: d, previous: previous, context: context, now: now, savesWhenDone: false)
        } else {
            ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: d, context: context, savesWhenDone: false)
        }
        do {
            try saveContext(context)
        } catch {
            for s in toSkip { s.skippedAt = nil }
            for (item, drafts) in draftsBefore { item.setDrafts = drafts }
            for b in activeBlocks { b.status = .active }
            d.status = .draft
            d.startDate = draftStart
            for (s, date, planned) in datesBefore { s.date = date; s.plannedDate = planned }
            for (item, load, plan, sized) in loadsBefore { item.suggestedLoad = load; item.plannedLoadsBySet = plan; item.sizedRecordData = sized }
            context.rollback()
            return Activation(outcome: .failed, notice: "\(d.name) couldn't start because your data couldn't be saved. Nothing was changed; it will try again.")
        }

        SessionItemEditService.pruneSkipRecords(in: context)
        MesoLifecycle.confirmStartNewMeso(on: startDay)
        AppStateBridge.setActiveMesoStartDate(startDay, in: context)

        var line = "\(d.name) started."
        if !toSkip.isEmpty { line += " \(toSkip.count) unfinished session\(toSkip.count == 1 ? "" : "s") from your last block \(toSkip.count == 1 ? "was" : "were") skipped." }
        UserDefaults.standard.set(line, forKey: noticeKey)
        return Activation(outcome: .activated, notice: line)
    }

    /// The one save activation makes (a seam: tests make it throw). Everything activation changes in the store lands in it.
    nonisolated(unsafe) static var saveContext: (ModelContext) throws -> Void = { try $0.save() }

    static let noticeKey = "meso.activationNotice"
    static var pendingNotice: String? { UserDefaults.standard.string(forKey: noticeKey) }
    static func dismissNotice() { UserDefaults.standard.removeObject(forKey: noticeKey) }
}

/// The block whose results size a new block's opening loads: the real previous block, never the prepared block being replaced.
enum PreviousBlock {
    /// The active non-maintenance block, unless it has nothing done in it (a block that was only seeded, such as the prepared block a
    /// second seed replaces): then the most recent other non-maintenance block that has completed sessions.
    static func resolve(excluding fresh: MesoBlock? = nil, in context: ModelContext) -> MesoBlock? {
        let blocks = ((try? context.fetch(FetchDescriptor<MesoBlock>())) ?? [])
            .filter { !$0.isMaintenance && $0.persistentModelID != fresh?.persistentModelID }
        func hasDoneWork(_ b: MesoBlock) -> Bool { b.sessions.contains { $0.status == .completed } }
        if let active = blocks.filter({ $0.status == .active }).max(by: { $0.startDate < $1.startDate }), hasDoneWork(active) { return active }
        return blocks.filter { $0.status != .draft && hasDoneWork($0) }.max { $0.startDate < $1.startDate }
    }
}
