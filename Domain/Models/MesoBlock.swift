import Foundation
import SwiftData

enum MesoStatus: String, Codable, CaseIterable {
    case draft
    case active
    case archived
}

/// Fixed days: each session belongs to its date. Flexible: the block is followed in program order, whatever the dates say.
enum ScheduleStyle: String, Codable, CaseIterable {
    case fixed
    case flexible
}

@Model
final class MesoBlock {
    // Sync-safe identity (optional for migration safety)
    var id: UUID?
    var createdAt: Date?
    var updatedAt: Date?

    var name: String
    var startDate: Date
    var status: MesoStatus

    /// Optional notes like “Cut block” / “Deload week 6” etc.
    var notes: String?
    
    /// Total number of weeks in this meso (hard weeks + deload if included).
    /// Used by CoachingEngine for phase detection.
    var totalWeeks: Int?

    /// True for a maintenance block (seeded by MaintenanceProgramSeeder), false for a
    /// regular meso. Distinguishes a maintenance block from a regular meso's own
    /// deload week — the two previously shared no block-level marker; the only
    /// existing signal was a fragile name match (`name.lowercased().contains("maintenance")`).
    /// Defaults to false for migration safety — existing regular mesos and any not
    /// explicitly marked maintenance are correctly treated as non-maintenance.
    var isMaintenance: Bool = false

    /// The block this one was started from ("Start next meso"). nil for a first block and for blocks created before this
    /// field existed; comparison then falls back to the previous non-maintenance block by `startDate`.
    var previousMesoId: UUID? = nil

    /// Whether the block has a deload week at all, for a block the lifter wrote (no wave letters): true = its final week is a
    /// deload (those items carry waveRaw "deload"), false = it has none. nil for every other block (generated waves, maintenance,
    /// blocks from before the field): their deload is read from the items / the position band, exactly as before.
    /// With a value set, `Session.mesoPhase` calls a week a deload only when its items say so, never by its position.
    var scheduledDeload: Bool? = nil

    /// The block's rest pattern: the days from each training day of the program week to the next, the last entry leading to the next
    /// week's first day. Lower Fri, Upper Mon, Tue, Wed, Thu is [3, 1, 1, 1, 1]. Written when the block is created (`TrainingDayGaps`);
    /// moving a session never changes it. nil = unknown.
    var dayGaps: [Int]? = nil

    /// How the block's sessions are scheduled, as `ScheduleStyle.rawValue`. nil or empty = Fixed days. A value this build does not know
    /// reads as Fixed days and is kept as it is. Read through `style`.
    var scheduleStyle: String? = nil

    var style: ScheduleStyle { ScheduleStyle(rawValue: scheduleStyle ?? "") ?? .fixed }

    /// The lifter's choice "No same body half on back-to-back days". nil = off. Read through `keepsHalvesApart`.
    var noBackToBackHalves: Bool? = nil

    var keepsHalvesApart: Bool { noBackToBackHalves == true }

    /// "Use Y from now on?" answered No: one entry per day and pair (`RepeatedSwap.key`), never asked again. nil = none.
    var declinedSwaps: [String]? = nil

    /// Sessions that belong to this meso
    @Relationship(deleteRule: .cascade) var sessions: [Session] = []

    init(
        id: UUID? = UUID(),
        createdAt: Date? = Date(),
        updatedAt: Date? = Date(),
        name: String,
        startDate: Date,
        status: MesoStatus = .draft,
        notes: String? = nil,
        totalWeeks: Int? = nil,
        isMaintenance: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt

        self.name = name
        self.startDate = startDate
        self.status = status
        self.notes = notes
        self.totalWeeks = totalWeeks
        self.isMaintenance = isMaintenance
    }
}
