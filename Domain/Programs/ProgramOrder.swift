import Foundation

/// The order a Flexible block is followed in: by week, then by place in the program. A session's date never decides it (finishing a session
/// overwrites its date). A block from before the program index falls back to the planned date inside the week.
///
/// Fixed days never asks: every reader keeps its own date order there. A session the lifter added has no place in the program's order, so
/// its date decides in both styles.
enum ProgramOrder {

    /// True when `session`'s block is followed in program order and the session has a place in it.
    static func applies(to session: Session) -> Bool { session.meso?.style == .flexible && !session.isAddedByLifter }

    static func precedes(_ a: Session, _ b: Session) -> Bool {
        (a.weekIndex, a.programIndex ?? Int.max, a.plannedDate ?? a.date) < (b.weekIndex, b.programIndex ?? Int.max, b.plannedDate ?? b.date)
    }
}
