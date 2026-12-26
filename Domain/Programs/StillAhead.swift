import Foundation

/// The one "still ahead" rule, for everything that changes or waits on a session that hasn't been trained.
///
/// Fixed days: a session's date decides, and each reader keeps the date check it has always made.
/// Flexible: the block is followed in program order, so a program session that is unstarted and not skipped is still ahead whatever its
/// date, and is never missed. A skipped session and one the lifter added have no place left in that order: their date decides, as on
/// Fixed days.
enum StillAhead {

    /// `byDate`: what the reader's own date check says.
    static func holds(_ session: Session, byDate: Bool) -> Bool {
        byDate || isAheadByProgramOrder(session)
    }

    static func isAheadByProgramOrder(_ session: Session) -> Bool {
        session.meso?.style == .flexible && !session.isAddedByLifter && BlockReschedule.isUnstarted(session)
    }
}
