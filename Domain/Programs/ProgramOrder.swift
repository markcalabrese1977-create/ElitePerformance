import Foundation
import SwiftData

/// The order a Flexible block is followed in: by week, then by place in the program. A session's date never decides it (finishing a session
/// overwrites its date). A block from before the program index falls back to the planned date inside the week.
///
/// Fixed days never asks: every reader keeps its own date order there. A session the lifter added has no place in the program's order, so
/// its date decides in both styles.
enum ProgramOrder {

    /// True when `session`'s block is followed in program order and the session has a place in it.
    static func applies(to session: Session) -> Bool { session.meso?.style == .flexible && !session.isAddedByLifter }

    /// The program sessions of a Flexible block still to do, whatever their dates. None for a Fixed days block.
    static func unfinished(in meso: MesoBlock) -> [Session] {
        guard meso.style == .flexible else { return [] }
        return meso.sessions.filter { applies(to: $0) && $0.status != .completed && $0.skippedAt == nil }.sorted(by: precedes)
    }

    /// Whether loading or replacing a program takes `session` off the current block. `byDate` is the Fixed days rule (dated from the new
    /// start on). A Flexible block is not cut by date: its program sessions still to do are the ones replaced, whatever their dates.
    static func isReplaced(_ session: Session, byDate: Bool) -> Bool {
        guard applies(to: session) else { return byDate }
        return session.meso?.status == .active && session.status != .completed && session.skippedAt == nil
    }

    /// The order the sessions of one block are numbered and checked in when weeks are inserted or removed. Fixed days: by date. Flexible:
    /// by week and place in the program, so a date the lifter moved never changes a session's place. An inserted session shares its source's
    /// program index but sits in the earlier week, so it comes first in both.
    static func numbering(_ a: Session, _ b: Session) -> Bool {
        if a.meso?.style == .flexible { return precedes(a, b) }
        return (a.date, a.programIndex ?? 0, a.insertedDeload == true ? 0 : 1) < (b.date, b.programIndex ?? 0, b.insertedDeload == true ? 0 : 1)
    }

    /// Sessions of one block as a list of what is left shows them, each once. Fixed days: by date. Flexible: in program order, each added
    /// session put in by its date.
    static func listed(_ sessions: [Session]) -> [Session] {
        var seen = Set<PersistentIdentifier>()
        let byDate = sessions.filter { seen.insert($0.persistentModelID).inserted }
            .sorted { ($0.date, $0.programIndex ?? 0) < ($1.date, $1.programIndex ?? 0) }
        guard byDate.first?.meso?.style == .flexible else { return byDate }
        var out = byDate.filter(applies).sorted(by: precedes)
        for added in byDate where !applies(to: added) { out.insert(added, at: out.firstIndex { $0.date > added.date } ?? out.endIndex) }
        return out
    }

    static func precedes(_ a: Session, _ b: Session) -> Bool {
        (a.weekIndex, a.programIndex ?? Int.max, a.plannedDate ?? a.date) < (b.weekIndex, b.programIndex ?? Int.max, b.plannedDate ?? b.date)
    }

    /// The sessions that come before `target`, the nearest last. `sessions` sorted by date.
    ///
    /// Fixed days, or an added target: the sessions dated before it. Followed in program order: the block's program sessions ahead of it in
    /// the program, whatever their dates, with each added session dated before the target put in by its date.
    static func sessions(before target: Session, in sessions: [Session]) -> [Session] {
#if DEBUG
        WorkCounter.orderingsBefore += 1
#endif
        let byDate = sessions.filter { $0.date < target.date }
        guard applies(to: target) else { return byDate }

        let block = target.meso?.persistentModelID
        var out = sessions.filter { $0.meso?.persistentModelID == block && applies(to: $0) && precedes($0, target) }.sorted(by: precedes)
        for added in byDate where added.meso?.persistentModelID == block && added.isAddedByLifter {
            out.insert(added, at: out.firstIndex { $0.date > added.date } ?? out.endIndex)
        }
        return out
    }

    /// The sessions whose work can be a source for `target`'s load, the nearest first. Fixed days, or an added target: the sessions dated
    /// before it. Followed in program order: the block's sessions ahead of it in the program, then other blocks' dated before it.
    static func sources(before target: Session, in sessions: [Session]) -> [Session] {
        let newestFirst = sessions.filter { $0.date < target.date }.sorted { $0.date > $1.date }
        guard applies(to: target) else { return newestFirst }
        let block = target.meso?.persistentModelID
        return Array(self.sessions(before: target, in: sessions.sorted { $0.date < $1.date })
            .filter { $0.meso?.persistentModelID == block }.reversed())
            + newestFirst.filter { $0.meso?.persistentModelID != block }
    }
}
