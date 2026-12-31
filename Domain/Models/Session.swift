import Foundation
import SwiftData

// MARK: - Session Status

enum SessionStatus: String, Codable, CaseIterable {
    case planned
    case inProgress
    case completed
}

// MARK: - Session Readiness

enum SessionReadiness: String, Codable {
    case fresh        // better than normal — aggressive increase threshold
    case normal       // baseline — standard evaluation
    case fatigued     // tired but trainable — hold load, no increases
    case compromised  // joint/injury issue — reduce load, shift reps up
}

/// Wording for a session marked "Reduced session" (illness, travel): the plan holds, and the day is evidence of nothing.
enum ReducedSession {
    static let label = "Reduced"
    static let coachLine = "Reduced session — your plan holds."
    static let explainer = "Counts as a reduced day: the plan holds, and it's left out of progress, records and comparisons."
}

/// Why the lifter said today may be off, from the one-tap prompt before a session. The plan does not change for any of them.
/// "Normal" is not a reason (it is the empty answer) and "short on time" is a constraint (`Session.shortOnTime`), not a readiness state.
enum ReadinessReason: String, Codable, CaseIterable {
    case stressed
    case poorSleep
    case runDown
    case irritable

    var label: String {
        switch self {
        case .stressed: return "Stressed"
        case .poorSleep: return "Poor sleep"
        case .runDown: return "Run down"
        case .irritable: return "Irritable"
        }
    }

    /// How the recap line says it, after "You flagged".
    var phrase: String {
        switch self {
        case .stressed: return "stress"
        case .poorSleep: return "poor sleep"
        case .runDown: return "feeling run down"
        case .irritable: return "feeling irritable"
        }
    }
}

/// The wording for what the lifter flagged. Pure, so the recap, History and the tests read the same strings. It never implies a load change.
enum ReadinessText {
    /// "stress", "poor sleep", "feeling run down", "short on time" in the order flagged.
    private static func phrases(_ reasons: [ReadinessReason], shortOnTime: Bool) -> [String] {
        reasons.map(\.phrase) + (shortOnTime ? ["short on time"] : [])
    }

    private static func list(_ items: [String]) -> String {
        switch items.count {
        case 0, 1: return items.first ?? ""
        case 2: return "\(items[0]) and \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }

    /// "You flagged poor sleep — the plan didn't change for it." nil when nothing was flagged.
    static func recapLine(reasons: [ReadinessReason], shortOnTime: Bool) -> String? {
        let items = phrases(reasons, shortOnTime: shortOnTime)
        guard !items.isEmpty else { return nil }
        let them = items.count == 1 ? "it" : "them"
        return "You flagged \(list(items)) — the plan didn't change for \(them)."
    }

    /// The one-line answer on the session screen: "Feeling: Normal", "Feeling: Stressed, Poor sleep", "Feeling: Run down, Short on time".
    /// No reasons and no Short on time reads as Normal (the answer was given).
    static func confirmationLine(reasons: [ReadinessReason], shortOnTime: Bool) -> String {
        var items = reasons.map(\.label)
        if items.isEmpty && !shortOnTime { items = ["Normal"] }
        if shortOnTime { items.append("Short on time") }
        return "Feeling: " + items.joined(separator: ", ")
    }

    /// The History suffix: "· Poor sleep · Short on time" (nil when nothing was flagged).
    static func historySuffix(reasons: [ReadinessReason], shortOnTime: Bool, reduced: Bool = false) -> String? {
        let items = reasons.map(\.label) + (shortOnTime ? ["Short on time"] : []) + (reduced ? [ReducedSession.label] : [])
        return items.isEmpty ? nil : items.map { "· \($0)" }.joined(separator: " ")
    }
}

// MARK: - Session

@Model
final class Session {
    // Sync-safe identity (optional for migration safety)
    var id: UUID?
    var createdAt: Date?
    var updatedAt: Date?

    // Core
    var date: Date
    var status: SessionStatus
    var completedAt: Date?

    /// 0 = not set yet, 1–5 = readiness rating for this session.
    var readinessStars: Int
    
    /// Structured readiness for coaching engine use. Default normal.
    var readinessRaw: String = "normal"

    var readiness: SessionReadiness {
        get { SessionReadiness(rawValue: readinessRaw) ?? .normal }
        set { readinessRaw = newValue.rawValue }
    }

    /// Optional text recap / notes for this session (end-of-workout recap writes here).
    var sessionNotes: String?

    /// Stored property kept for migration compatibility.
    var weekInMeso: Int?

    var meso: MesoBlock?

    /// Stable order within a mesocycle: 1...N
    /// Optional for migration safety with existing stores.
    var programIndex: Int?

    var dayLabel: String?

    /// True on the sessions of a deload week the user inserted into the block (as opposed to one
    /// the program generated). Optional for lightweight migration; nil and false both mean "not inserted".
    var insertedDeload: Bool?

    /// The day this session is scheduled for. Set at creation (= `date`), moved only by the services that move
    /// planned sessions (Rest today, insert / remove deload week), and NEVER by completion: finishing a session
    /// overwrites `date` with the completion time, so this is what tells a late or missed session from an on-time
    /// one. nil on sessions from before the field existed (only planned ones are backfilled), meaning "unknown".
    /// Optional Date: SwiftData lightweight migration, no schema version bump.
    var plannedDate: Date?

    /// True when `plannedDate` was recorded by Session creation (and has only been moved by the services above), so
    /// it is the real schedule. nil when the date was derived later (`PlannedDateBackfill`) or never existed:
    /// analytics must not read "planned, not done" off a derived date as a missed session. Additive optional Bool.
    var plannedDateExact: Bool?

    /// When the lifter chose "Skip" on a missed planned session (the overdue card / the Program tab's Missed row). The session stays `planned`
    /// and dated where it was, so the missed-session and fatigue signals still count it; this only takes it off the overdue surfaces.
    /// nil = not skipped. Additive optional Date: lightweight migration, no schema version bump.
    var skippedAt: Date?

    /// The one-tap prompt before a session ("Ask how I'm feeling"). nil = never answered; [] = answered Normal; else the `ReadinessReason` raw values.
    /// Informational only: nothing reads it to change a load, a set count or a decision. Additive optional: lightweight migration.
    var readinessReasonsRaw: [String]?

    /// "Short on time" from the same prompt: a constraint on today, stored apart from the readiness reasons. Informational only.
    var shortOnTime: Bool?

    /// "Reduced session": a deliberately cut-down day (illness, travel). nil = normal; true = reduced. While true the session is evidence of nothing:
    /// coaching holds the plan, and it is left out of block verdicts, e1RM peaks, PRs, "Last A:" and the recap comparison.
    /// Additive optional Bool: lightweight migration, no schema version bump.
    var isReduced: Bool?

    /// False for a reduced session: the one test every reader of past performance applies.
    var countsAsPerformance: Bool { isReduced != true }

    /// At least one set was logged (reps recorded), on any lift. A skipped set is not a logged one.
    var hasLoggedSet: Bool {
#if DEBUG
        WorkCounter.loggedSetReads += 1
#endif
        return items.contains { $0.actualReps.contains { $0 > 0 } }
    }

    /// Sets were logged, it was never finished (or skipped), and it is dated before today: Today shows it as "Unfinished", and
    /// closing it keeps its own date.
    func isUnfinished(asOf now: Date, calendar: Calendar = .current) -> Bool {
        status != .completed && skippedAt == nil && date < calendar.startOfDay(for: now) && hasLoggedSet
    }

    /// Completed with at least one logged set: the ONE test for counting sessions and for comparing with an earlier one. A session
    /// completed with every set skipped (stored by earlier versions; Finish skips it now) is history, not a workout.
    /// `SessionRecord.isPerformed` (analytics) and `SessionBackupDTO.isPerformed` (a backup file) are the same test.
    nonisolated var isPerformed: Bool { status == .completed && hasLoggedSet }

    /// The reasons as the enum, in stored order. An unknown raw value (a reason written by a newer build) is ignored here and kept in `readinessReasonsRaw`,
    /// so it never crashes a read, fails a restore, or is lost on the next export.
    var readinessReasons: [ReadinessReason] { (readinessReasonsRaw ?? []).compactMap(ReadinessReason.init(rawValue:)) }

    /// When the first working set of this session was logged. Stamped once (`stampStartIfNeeded`) and never overwritten,
    /// not by later sets, edits or a reopened session. nil for sessions logged before this existed. The app's own
    /// duration is `completedAt - startedAt`. Additive optional Date.
    var startedAt: Date?

    /// Records `now` as the start the first time it is called; a later call changes nothing.
    @discardableResult
    func stampStartIfNeeded(_ now: Date = Date()) -> Bool {
        guard startedAt == nil else { return false }
        startedAt = now
        return true
    }

    /// The app's own session length (from the first logged set to completion). nil without both ends.
    var appDuration: TimeInterval? {
        guard let startedAt, let completedAt, completedAt > startedAt else { return nil }
        return completedAt.timeIntervalSince(startedAt)
    }

    /// Alias used throughout the app.
    var weekIndex: Int {
        get { weekInMeso ?? 1 }
        set { weekInMeso = newValue }
    }

    /// Exercises for this session.
    @Relationship(deleteRule: .cascade) var items: [SessionItem] = []

    // MARK: - HealthKit / Apple Workout Summary

    /// Linked HealthKit workout UUID (string form). Used as our “already synced” flag.
    var hkWorkoutUUID: String?

    var hkWorkoutStart: Date?
    var hkWorkoutEnd: Date?

    /// Workout duration in seconds.
    var hkDuration: Double

    /// Calories (kcal)
    var hkActiveCalories: Double
    var hkTotalCalories: Double

    /// Heart Rate (bpm)
    var hkAvgHeartRate: Double
    var hkMaxHeartRate: Double

    // MARK: - HealthKit HR UI series

    /// Zone durations in seconds
    var hkZone1Seconds: Double
    var hkZone2Seconds: Double
    var hkZone3Seconds: Double
    var hkZone4Seconds: Double
    var hkZone5Seconds: Double

    /// Downsampled HR series for sparkline (bpm)
    var hkHeartRateSeriesBPM: [Double]
    var hkHeartRateSeriesStepSeconds: Double

    /// Post-workout HR mini chart (bpm)
    var hkPostWorkoutHeartRateBPM: [Double]
    var hkPostWorkoutHeartRateStepSeconds: Double

    /// Whether the readings behind the graph (and zones) and the recovery series reached the window's end. A complete series is
    /// final. nil: none stored, or stored before this was recorded.
    var hkGraphComplete: Bool? = nil
    var hkRecoveryComplete: Bool? = nil

    /// How many real readings the recovery series was made from. nil: stored before they were counted, or none.
    var hkRecoverySampleCount: Int? = nil

    /// The lifter chose this session's workout by hand, or removed it (then there is no `hkWorkoutUUID`). The automatic
    /// search leaves such a session's link as it is. nil: never touched by hand.
    var hkWorkoutSetByHand: Bool? = nil

    /// The recovery figure (`RecoveryFigure`): heart rate at the end of the workout, heart rate at least two minutes after it,
    /// and the seconds between those two readings. All three together or none. Once stored it is final.
    var hkRecoveryStartBPM: Double? = nil
    var hkRecoveryLaterBPM: Double? = nil
    var hkRecoveryLaterSeconds: Double? = nil

    init(
        id: UUID? = UUID(),
        createdAt: Date? = Date(),
        updatedAt: Date? = Date(),

        date: Date,
        status: SessionStatus = .planned,
        readinessStars: Int = 0,
        sessionNotes: String? = nil,
        weekIndex: Int = 1,
        dayLabel: String? = nil,
        items: [SessionItem] = [],
        completedAt: Date? = nil,
        programIndex: Int? = nil,

        hkWorkoutUUID: String? = nil,
        hkWorkoutStart: Date? = nil,
        hkWorkoutEnd: Date? = nil,
        hkDuration: Double = 0,
        hkActiveCalories: Double = 0,
        hkTotalCalories: Double = 0,
        hkAvgHeartRate: Double = 0,
        hkMaxHeartRate: Double = 0,

        hkZone1Seconds: Double = 0,
        hkZone2Seconds: Double = 0,
        hkZone3Seconds: Double = 0,
        hkZone4Seconds: Double = 0,
        hkZone5Seconds: Double = 0,

        hkHeartRateSeriesBPM: [Double] = [],
        hkHeartRateSeriesStepSeconds: Double = 0,

        hkPostWorkoutHeartRateBPM: [Double] = [],
        hkPostWorkoutHeartRateStepSeconds: Double = 0
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt

        self.date = date
        self.plannedDate = date
        self.plannedDateExact = true
        self.status = status
        self.completedAt = completedAt

        self.readinessStars = readinessStars
        self.sessionNotes = sessionNotes
        self.weekInMeso = weekIndex
        self.dayLabel = dayLabel
        self.items = items
        self.programIndex = programIndex

        self.hkWorkoutUUID = hkWorkoutUUID
        self.hkWorkoutStart = hkWorkoutStart
        self.hkWorkoutEnd = hkWorkoutEnd

        self.hkDuration = hkDuration
        self.hkActiveCalories = hkActiveCalories
        self.hkTotalCalories = hkTotalCalories

        self.hkAvgHeartRate = hkAvgHeartRate
        self.hkMaxHeartRate = hkMaxHeartRate

        self.hkZone1Seconds = hkZone1Seconds
        self.hkZone2Seconds = hkZone2Seconds
        self.hkZone3Seconds = hkZone3Seconds
        self.hkZone4Seconds = hkZone4Seconds
        self.hkZone5Seconds = hkZone5Seconds

        self.hkHeartRateSeriesBPM = hkHeartRateSeriesBPM
        self.hkHeartRateSeriesStepSeconds = hkHeartRateSeriesStepSeconds

        self.hkPostWorkoutHeartRateBPM = hkPostWorkoutHeartRateBPM
        self.hkPostWorkoutHeartRateStepSeconds = hkPostWorkoutHeartRateStepSeconds
    }
}

// MARK: - Session Item (per-exercise)

@Model
final class SessionItem {
    // Sync-safe identity (optional for migration safety)
    var id: UUID?
    var createdAt: Date?
    var updatedAt: Date?

    /// Display order within the session (1-based).
    var order: Int

    /// ID of the exercise in `ExerciseCatalog` / `CatalogExercise`.
    var exerciseId: String

    /// Durable display-name snapshot for history / recap portability.
    var exerciseNameSnapshot: String?

    // Planned targets (flattened execution defaults)
    var targetReps: Int
    var targetSets: Int
    var targetRIR: Int
    var suggestedLoad: Double

    // Resolved DUP prescription metadata (optional for migration safety)
    var waveRaw: String?
    var priorityRaw: String?

    var setMin: Int?
    var setMax: Int?

    var repMin: Int?
    var repMax: Int?

    var targetRIRMin: Int?
    var targetRIRMax: Int?

    var intensifierRaw: String?
    var intensifierNotes: String?
    var prescriptionNotes: String?

    /// Optional per-set logs (for future richer analytics).
    @Relationship(deleteRule: .cascade) var logs: [SetLog] = []

    // Planned pattern per set (v1)
    var plannedRepsBySet: [Int] = []
    var plannedLoadsBySet: [Double] = []
    var plannedRIRsBySet: [Int] = []

    /// True once the user has manually edited this session's plan (per-set load/
    /// reps/RIR or the default steppers) in the Program tab. Auto writes
    /// (materializer, anchor, carry-forward, coaching bump) leave it false.
    /// Carry-forward's bump write-back overwrites only unedited (false) future
    /// plans, so a user's manual edit is never clobbered. Defaults false, so
    /// existing auto-seeded sessions are eligible for the first post-fix bump.
    /// Additive Bool-with-default → SwiftData lightweight migration, no schema
    /// version bump needed (same pattern as MesoBlock.isMaintenance).
    var planEdited: Bool = false

    /// True once any write (carry-forward, a refresh, a prescription change, the lifter) has put a planned load on this item after
    /// block setup. `PlaceholderRefresh` reads it to tell a load still at its block-setup value from one that has been written. nil and
    /// false both mean "not written since setup"; `LoadEverWrittenBackfill` carries the old `updatedAt` reading over for existing items.
    /// Optional, so it is additive (lightweight migration) and absent in old backups.
    var loadEverWritten: Bool?

    /// When a swap or Replace sized this item's load for its new lift. While set, `PlaceholderRefresh` leaves the load alone unless the
    /// lift has a counted performance dated after it. Cleared by any later write of a planned load and by a hand edit (`stampIfChanged`).
    /// Optional: additive, lightweight migration, and absent in old backups.
    var loadSizedAt: Date?

    /// The lift this item held before the session screen's Swap put another in its place (canonical id). Cleared when the lifter swaps
    /// back, and by a Replace, which changes the plan itself. "Use Y from now on?" reads it (`RepeatedSwap`).
    /// Optional: additive, lightweight migration; absent in backups when unset and in old backups.
    var replacedExerciseId: String? = nil

    /// What the opening load was sized to and from (`SizedRecord`, encoded). Nil when the app never sized it; no decision reads it.
    var sizedRecordData: Data? = nil

    var sizedRecord: SizedRecord? {
        get { sizedRecordData.flatMap { try? JSONDecoder().decode(SizedRecord.self, from: $0) } }
        set {
            sizedRecordData = newValue.flatMap { record in
                var record = record
                record.exerciseId = ExerciseCatalog.canonicalExerciseId(for: record.exerciseId)
                return try? JSONEncoder().encode(record)
            }
        }
    }

    /// An optional free-text note for THIS exercise in THIS session (1.4). Not carried forward: no copy path (carry-forward, next meso,
    /// plan propagation, re-add) reads it. Shown in the session's history and the exercise history sheet. Optional: additive, lightweight
    /// migration, and absent in old backups.
    var sessionNote: String?

    /// Typed values and switches on sets that are not logged (`SetDraft`, keyed by set index). Read and written by the session screen alone;
    /// nothing that judges, plans, reports or exports reads it, and it is not in backups. Cleared when the set is logged or skipped, and on
    /// the whole item when the session is finished or skipped or the exercise is swapped. Optional: additive, lightweight migration.
    var setDrafts: Data?

    // Simple inline logging (what you’re using now)
    var actualReps: [Int] = []
    var actualLoads: [Double] = []
    var actualRIRs: [Int] = []
    var usedRestPauseFlags: [Bool] = []
    var restPausePatternsBySet: [String] = []
    var dropSetPatternsBySet: [String] = []
    var setFeedbackBySet: [String] = []
    var pumpRatingsBySet: [Int] = []

    var isCompleted: Bool
    /// DEPRECATED (1.4): nothing writes it any more (new items stay false) and nothing reads it. It is kept only so old backups decode and
    /// round-trip. The records are the PR events (`PersonalRecords`, `PRRebuildService.recordItems`), derived on demand.
    var isPR: Bool

    var coachNote: String?
    var loadOverrideReasonRaw: String? = nil

    var loadOverrideReason: LoadOverrideReason? {
        get {
            guard let raw = loadOverrideReasonRaw else { return nil }
            return LoadOverrideReason(rawValue: raw)
        }
        set { loadOverrideReasonRaw = newValue?.rawValue }
    }
    var nextSuggestedLoad: Double?

    // MARK: Top set (optional; nil on every item that has no top set)
    //
    // Back-off rows are 0..<targetSets; top rows sit at the tail (targetSets..<targetSets +
    // topCount). The role comes from the ROW (setRolesBySet[idx] == "top"), never from the order
    // sets were logged. All four fields are nil on an item without a top set, which then behaves
    // exactly as before (no migration). Additive optionals: lightweight migration.

    /// Index-aligned with the per-set arrays: "top" or "" (back-off). nil = no top set.
    var setRolesBySet: [String]?
    var topRepMin: Int?
    var topRepMax: Int?
    var topRIR: Int?

    /// The number of back-off sets the PROGRAM prescribes for this session. `targetSets` is what this
    /// session is set up to run and is changed by the in-session Add Set; `prescribedSets` is changed
    /// only by a prescription edit (materialization, Change prescription, the Program tab, volume
    /// regulation, insert deload, next-meso clone). nil on data from before the key existed: readers use
    /// `effectivePrescribedSets`, which then falls back to `targetSets` (today's behavior).
    var prescribedSets: Int?

    init(
        id: UUID? = UUID(),
        createdAt: Date? = Date(),
        updatedAt: Date? = Date(),

        order: Int,
        exerciseId: String,
        exerciseNameSnapshot: String? = nil,
        targetReps: Int,
        targetSets: Int,
        targetRIR: Int,
        suggestedLoad: Double,

        waveRaw: String? = nil,
        priorityRaw: String? = nil,
        setMin: Int? = nil,
        setMax: Int? = nil,
        repMin: Int? = nil,
        repMax: Int? = nil,
        targetRIRMin: Int? = nil,
        targetRIRMax: Int? = nil,
        intensifierRaw: String? = nil,
        intensifierNotes: String? = nil,
        prescriptionNotes: String? = nil,

        plannedRepsBySet: [Int] = [],
        plannedLoadsBySet: [Double] = [],
        plannedRIRsBySet: [Int] = [],
        logs: [SetLog] = [],
        actualReps: [Int] = [],
        actualLoads: [Double] = [],
        actualRIRs: [Int] = [],
        usedRestPauseFlags: [Bool] = [],
        restPausePatternsBySet: [String] = [],
        dropSetPatternsBySet: [String] = [],
        setFeedbackBySet: [String] = [],
        pumpRatingsBySet: [Int] = [],
        isCompleted: Bool = false,
        isPR: Bool = false,
        coachNote: String? = nil,
        nextSuggestedLoad: Double? = nil,
        loadOverrideReasonRaw: String? = nil,
        prescribedSets: Int? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt

        // A new item is born prescribed: what it is created with is what the program prescribes.
        self.prescribedSets = prescribedSets ?? targetSets
        self.order = order
        self.exerciseId = exerciseId
        self.exerciseNameSnapshot = exerciseNameSnapshot
        self.loadEverWritten = false

        self.targetReps = targetReps
        self.targetSets = targetSets
        self.targetRIR = targetRIR
        self.suggestedLoad = suggestedLoad

        self.waveRaw = waveRaw
        self.priorityRaw = priorityRaw
        self.setMin = setMin
        self.setMax = setMax
        self.repMin = repMin
        self.repMax = repMax
        self.targetRIRMin = targetRIRMin
        self.targetRIRMax = targetRIRMax
        self.intensifierRaw = intensifierRaw
        self.intensifierNotes = intensifierNotes
        self.prescriptionNotes = prescriptionNotes

        self.plannedRepsBySet = plannedRepsBySet
        self.plannedLoadsBySet = plannedLoadsBySet
        self.plannedRIRsBySet = plannedRIRsBySet
        self.logs = logs

        self.actualReps = actualReps
        self.actualLoads = actualLoads
        self.actualRIRs = actualRIRs
        self.usedRestPauseFlags = usedRestPauseFlags
        self.restPausePatternsBySet = restPausePatternsBySet
        self.dropSetPatternsBySet = dropSetPatternsBySet
        self.setFeedbackBySet = setFeedbackBySet
        self.pumpRatingsBySet = pumpRatingsBySet

        self.isCompleted = isCompleted
        self.isPR = isPR

        self.coachNote = coachNote
        self.nextSuggestedLoad = nextSuggestedLoad
        self.loadOverrideReasonRaw = loadOverrideReasonRaw
    }
}

// MARK: - Swap record

extension SessionItem {
    /// Call before an in-session swap writes the new id. The first lift swapped out stays the record through further swaps.
    func recordSwap(to newExerciseId: String) {
        let original = ExerciseCatalog.canonicalExerciseId(for: replacedExerciseId ?? exerciseId)
        replacedExerciseId = ExerciseCatalog.canonicalExerciseId(for: newExerciseId) == original ? nil : original
    }
}

// MARK: - Top-set roles

extension SessionItem {
    static let topRole = "top"

    /// Row indices whose role is "top", ascending.
    var topRowIndices: [Int] {
        (setRolesBySet ?? []).enumerated().compactMap { $0.element == Self.topRole ? $0.offset : nil }
    }

    /// Number of top rows (0 when the item has no top set).
    var topCount: Int { topRowIndices.count }

    var hasTopSet: Bool { topCount > 0 }

    /// The prescribed back-off set count (see `prescribedSets`); `targetSets` for data without the key.
    var effectivePrescribedSets: Int { prescribedSets ?? targetSets }

    /// The fewest sets that still hold every logged one: up to the last back-off row with reps. 0 when nothing is logged.
    var loggedSetFloor: Int { backOffValues(actualReps).lastIndex { $0 > 0 }.map { $0 + 1 } ?? 0 }

    /// `n`, except that a LOWER count stops at the logged sets (and never goes above the count the item has).
    func keepingLoggedSets(_ n: Int) -> Int { n < targetSets ? max(n, min(loggedSetFloor, targetSets)) : n }

    /// A prescription edit: both the session's set count and the prescribed count move. Never below the sets already logged.
    func setPrescribedSets(_ requested: Int) {
        let n = keepingLoggedSets(requested)
        clearSetDraftsIfLayoutChanges(toSets: n, roles: setRolesBySet)
        targetSets = n
        prescribedSets = n
    }

    /// A change of which rows are top sets (or of having one at all).
    func setRoles(_ roles: [String]?) {
        clearSetDraftsIfLayoutChanges(toSets: targetSets, roles: roles)
        setRolesBySet = roles
    }

    /// Drafts are kept by set number, so a new set count or new set roles would put them on other sets: they are cleared. Call before
    /// writing. (Add Set on the session screen does not come through here: that screen moves each draft with its own row.)
    func clearSetDraftsIfLayoutChanges(toSets sets: Int, roles: [String]?) {
        let tops = (roles ?? []).enumerated().filter { $0.element == Self.topRole }.map(\.offset)
        if setDrafts != nil, sets != targetSets || tops != topRowIndices { setDrafts = nil }
    }

    /// What a write to an item can change: the plan, the logged sets and the notes. Taken before a write, compared after it.
    struct WriteFingerprint: Equatable {
        let load: [Double], reps: [Int], rirs: [Int], suggested: Double, rest: [String]
        let actualReps: [Int], actualLoads: [Double], actualRIRs: [Int]
        let targetSets: Int, targetReps: Int, targetRIR: Int, planEdited: Bool
        let coachNote: String?, prescriptionNotes: String?
    }

    func writeFingerprint() -> WriteFingerprint {
        WriteFingerprint(load: plannedLoadsBySet, reps: plannedRepsBySet, rirs: plannedRIRsBySet, suggested: suggestedLoad,
                         rest: [waveRaw ?? "", priorityRaw ?? "", "\(setMin ?? -1)-\(setMax ?? -1)", "\(repMin ?? -1)-\(repMax ?? -1)", "\(targetRIRMin ?? -1)-\(targetRIRMax ?? -1)"],
                         actualReps: actualReps, actualLoads: actualLoads, actualRIRs: actualRIRs,
                         targetSets: targetSets, targetReps: targetReps, targetRIR: targetRIR, planEdited: planEdited,
                         coachNote: coachNote, prescriptionNotes: prescriptionNotes)
    }

    /// Stamps `updatedAt` (and `loadEverWritten`, when a planned load moved) if anything changed since `before`. True when it stamped.
    /// A moved load or a new hand edit also ends the swap's claim on the load (`loadSizedAt`).
    @discardableResult
    func stampIfChanged(since before: WriteFingerprint, now: Date = Date()) -> Bool {
        let after = writeFingerprint()
        guard after != before else { return false }
        updatedAt = now
        if after.load != before.load || after.suggested != before.suggested { loadEverWritten = true }
        // Zeros are padding (a save sizes the arrays to the screen's rows), so only the loads themselves are compared.
        if after.suggested != before.suggested || after.load.filter({ $0 != 0 }) != before.load.filter({ $0 != 0 })
            || (after.planEdited && !before.planEdited) {
            loadSizedAt = nil
        }
        return true
    }

    func isTopRow(_ index: Int) -> Bool {
        guard let roles = setRolesBySet, roles.indices.contains(index) else { return false }
        return roles[index] == Self.topRole
    }

    /// Planned values of the back-off rows only (every row that is not a top row). For an item with
    /// no top set this is the whole array.
    func backOffValues<T>(_ array: [T]) -> [T] {
        array.enumerated().filter { !isTopRow($0.offset) }.map(\.element)
    }

    /// Planned values of the top rows only, in row order (missing rows read as `fallback`).
    func topValues<T>(_ array: [T], fallback: T) -> [T] {
        topRowIndices.map { $0 < array.count ? array[$0] : fallback }
    }

    /// Rebuilds the planned arrays of an UNLOGGED item for `count` back-off rows: the back-off segment
    /// is truncated or extended by repeating its last value, the top tail (loads, reps, RIRs) and the
    /// role array are kept in step. `backOffLoad`, when given, fills every back-off load slot.
    /// With no top set it only sets targetSets-many loads, as carry-forward always did.
    func resizeBackOffs(to count: Int, backOffLoad: Double? = nil) {
        let n = keepingLoggedSets(max(0, count))
        let old = targetSets
        let oldTopRows = topRowIndices   // read before the roles move
        func fit<T>(_ values: [T], fallback: T) -> [T] {
            // The arrays carry empty padding slots past the planned sets (the Program editor keeps four). Growing repeats the last
            // PLANNED set, never a padding slot, so a new set copies the set before it.
            let base = old > 0 && values.count > old ? Array(values.prefix(old)) : values
            if base.count >= n { return Array(base.prefix(n)) }
            let pad = base.last ?? fallback
            return base + Array(repeating: pad, count: n - base.count)
        }
        let topLoads = topValues(plannedLoadsBySet, fallback: 0.0)
        let topReps = topValues(plannedRepsBySet, fallback: topRepMin ?? targetReps)
        let topRIRs = topValues(plannedRIRsBySet, fallback: topRIR ?? targetRIR)
        let backReps = fit(backOffValues(plannedRepsBySet), fallback: targetReps)
        let backRIRs = fit(backOffValues(plannedRIRsBySet), fallback: targetRIR)
        let backLoads = backOffLoad.map { Array(repeating: $0, count: n) } ?? fit(backOffValues(plannedLoadsBySet), fallback: 0.0)
        let tops = topLoads.count
        setPrescribedSets(n)
        plannedLoadsBySet = backLoads + topLoads
        if tops > 0 {
            plannedRepsBySet = backReps + topReps
            plannedRIRsBySet = backRIRs + topRIRs
            setRolesBySet = Self.roles(backOffs: n, tops: tops)
            if n != old { moveLoggedRows(from: oldTopRows, toBackOffs: n) }
        }
    }

    /// What was logged moves with its row when the back-off count changes: back-offs keep their position, top sets stay on the top rows.
    private func moveLoggedRows(from tops: [Int], toBackOffs n: Int) {
        func moved<T>(_ a: [T], empty: T) -> [T] {
            guard !a.isEmpty else { return a }
            var back = a.enumerated().filter { !tops.contains($0.offset) }.map(\.element)
            while back.count < n { back.append(empty) }
            let top = tops.map { $0 < a.count ? a[$0] : empty }
            return Array(back.prefix(n)) + top + Array(back.dropFirst(n))
        }
        actualReps = moved(actualReps, empty: 0)
        actualLoads = moved(actualLoads, empty: 0)
        actualRIRs = moved(actualRIRs, empty: RIREntry.unsetArray(count: 1)[0])
        usedRestPauseFlags = moved(usedRestPauseFlags, empty: false)
        restPausePatternsBySet = moved(restPausePatternsBySet, empty: "")
        dropSetPatternsBySet = moved(dropSetPatternsBySet, empty: "")
        setFeedbackBySet = moved(setFeedbackBySet, empty: "")
        pumpRatingsBySet = moved(pumpRatingsBySet, empty: 0)
    }

    /// Takes `src`'s prescription and planned rows together: the set count, each row's reps, RIR and load, the set roles and the
    /// top spec. Rows end at the prescribed count (plus the top rows): the source's spare rows do not come along. A bodyweight lift
    /// takes no load. Nothing logged, noted on the day or rated is read or written. The one copy for Apply to block, apply forward and
    /// a block-length change.
    func takePlan(from src: SessionItem, bodyweight: Bool) {
        targetReps = src.targetReps
        setPrescribedSets(src.effectivePrescribedSets)
        let n = max(0, targetSets)
        let tops = src.topCount
        setRoles(tops > 0 ? SessionItem.roles(backOffs: n, tops: tops) : nil)
        targetRIR = src.targetRIR
        suggestedLoad = bodyweight ? 0 : src.suggestedLoad
        waveRaw = src.waveRaw; priorityRaw = src.priorityRaw
        setMin = src.setMin; setMax = src.setMax; repMin = src.repMin; repMax = src.repMax
        targetRIRMin = src.targetRIRMin; targetRIRMax = src.targetRIRMax
        intensifierRaw = src.intensifierRaw; intensifierNotes = src.intensifierNotes
        prescriptionNotes = src.prescriptionNotes
        func rows<T>(_ a: [T], fill: T) -> [T] {
            a.count >= n ? Array(a.prefix(n)) : a + Array(repeating: a.last ?? fill, count: n - a.count)
        }
        plannedRepsBySet = rows(src.backOffValues(src.plannedRepsBySet), fill: src.targetReps)
            + src.topValues(src.plannedRepsBySet, fallback: src.topRepMin ?? src.targetReps)
        plannedRIRsBySet = rows(src.backOffValues(src.plannedRIRsBySet), fill: src.targetRIR)
            + src.topValues(src.plannedRIRsBySet, fallback: src.topRIR ?? src.targetRIR)
        plannedLoadsBySet = bodyweight
            ? Array(repeating: 0.0, count: n + tops)
            : rows(src.backOffValues(src.plannedLoadsBySet), fill: src.suggestedLoad) + src.topValues(src.plannedLoadsBySet, fallback: 0.0)
        topRepMin = src.topRepMin; topRepMax = src.topRepMax; topRIR = src.topRIR
    }

    /// A set count that just grew from `oldCount` (an item with no top set): every new planned row copies the planned load, reps and RIR
    /// of the last row that existed before it. Arrays shorter than the new count are extended. Nothing changes when the count did not grow.
    func seedNewPlannedSets(from oldCount: Int) {
        let n = targetSets
        guard oldCount >= 1, n > oldCount else { return }
        func grow<T>(_ a: [T]) -> [T] {
            guard a.count >= oldCount else { return a }
            var out = a
            while out.count < n { out.append(a[oldCount - 1]) }
            for i in oldCount..<n { out[i] = a[oldCount - 1] }
            return out
        }
        plannedLoadsBySet = grow(plannedLoadsBySet)
        plannedRepsBySet = grow(plannedRepsBySet)
        plannedRIRsBySet = grow(plannedRIRsBySet)
    }

    /// Puts back what the planned rows stored beyond what an edit owns: past the rows it wrote, and past `owned` (the whole
    /// layout an item with a top set had). `loads`, `reps` and `rirs` are the arrays as they were before the edit.
    func keepPlannedRows(loads: [Double], reps: [Int], rirs: [Int], past owned: Int) {
        func keeping<T: Equatable>(_ new: [T], of stored: [T], blank: T) -> [T] {
            let start = max(new.count, owned)
            guard stored.count > start, stored[start...].contains(where: { $0 != blank }) else { return new }   // padding alone is not a value
            return new + Array(repeating: blank, count: start - new.count) + stored[start...]
        }
        plannedLoadsBySet = keeping(plannedLoadsBySet, of: loads, blank: 0)
        plannedRepsBySet = keeping(plannedRepsBySet, of: reps, blank: 0)
        plannedRIRsBySet = keeping(plannedRIRsBySet, of: rirs, blank: 0)
    }

    /// The base prescription follows its planned rows, never one of them: for reps, RIR and load separately, when every planned back-off
    /// row holds the same value the base takes it; otherwise the base is left as it is. A stored 0 is an unset row, so it agrees with
    /// nothing. A bodyweight lift has no load base to follow. The one rule for a save of the session screen and for the per-set editors.
    func syncBase() {
        let rows = (0..<max(0, targetSets)).filter { !isTopRow($0) }
        func shared<T: Comparable & AdditiveArithmetic>(_ values: [T]) -> T? {
            guard let first = rows.first, values.indices.contains(first), values[first] > .zero,
                  rows.allSatisfy({ values.indices.contains($0) && values[$0] == values[first] }) else { return nil }
            return values[first]
        }
        if let reps = shared(plannedRepsBySet), reps != targetReps { targetReps = reps }
        if let rir = shared(plannedRIRsBySet), rir != targetRIR { targetRIR = rir }
        if let load = shared(plannedLoadsBySet), load != suggestedLoad {
            let customs = (try? modelContext?.fetch(FetchDescriptor<CustomExercise>())) ?? []
            if !ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: customs) { suggestedLoad = load }
        }
    }

    /// One row of a stored array; `blank` for a row the array does not reach.
    static func row<T>(_ a: [T], _ index: Int, _ blank: T) -> T { a.indices.contains(index) ? a[index] : blank }

    /// Writes one row without ever adding a blank element: past the end the array grows only for a value, with blanks in the
    /// rows before it. A nil `blank` means the value is kept whatever it is (a logged set's load can be 0).
    static func put<T: Equatable>(_ value: T, at index: Int, in a: inout [T], blank: T?, filler: T? = nil) {
        guard index >= 0 else { return }
        if index < a.count { a[index] = value; return }
        guard value != blank, let gap = blank ?? filler else { return }
        a.append(contentsOf: repeatElement(gap, count: index - a.count))
        a.append(value)
    }

    /// A new item with no rep band to copy stores the one the session screen would show for the lift, so the coach reads that
    /// range and not one derived from the planned rows.
    func storeRepBandIfNone() {
        guard repMin == nil || repMax == nil else { return }
        let range = RepRangeRulebook.range(forExerciseId: exerciseId, exerciseName: exerciseNameSnapshot)
        repMin = range.min; repMax = range.max
    }

    /// Every per-row array reaches row `index`, blank where nothing was entered: a skipped set has its row in all of them.
    /// A longer array is left as it is.
    func reachRow(_ index: Int) {
        func grow<T>(_ a: inout [T], _ blank: T) {
            if a.count <= index { a.append(contentsOf: repeatElement(blank, count: index + 1 - a.count)) }
        }
        grow(&plannedRepsBySet, 0); grow(&plannedLoadsBySet, 0); grow(&plannedRIRsBySet, 0)
        grow(&actualReps, 0); grow(&actualLoads, 0); grow(&actualRIRs, RIREntry.unset)
        grow(&usedRestPauseFlags, false); grow(&restPausePatternsBySet, ""); grow(&dropSetPatternsBySet, "")
        grow(&setFeedbackBySet, ""); grow(&pumpRatingsBySet, 0)
        if var roles = setRolesBySet { grow(&roles, ""); setRolesBySet = roles }
    }

    /// Opens an empty row at `index`, moving the stored rows from there down one. An array that holds nothing from there on is
    /// left as it is: there is nothing to move, and a blank element is never added.
    func insertBlankRow(at index: Int) {
        func open<T: Equatable>(_ a: inout [T], _ empty: T) {
            if index >= 0, index < a.count, a[index...].contains(where: { $0 != empty }) { a.insert(empty, at: index) }
        }
        open(&plannedRepsBySet, 0); open(&plannedLoadsBySet, 0); open(&plannedRIRsBySet, 0)
        open(&actualReps, 0); open(&actualLoads, 0); open(&actualRIRs, RIREntry.unset)
        open(&usedRestPauseFlags, false); open(&restPausePatternsBySet, ""); open(&dropSetPatternsBySet, "")
        open(&setFeedbackBySet, ""); open(&pumpRatingsBySet, 0)
        if var roles = setRolesBySet { open(&roles, ""); setRolesBySet = roles }
    }

    /// Empties every logged value and switch, keeping the rows: a swap, where they were the old lift's.
    func clearLoggedRows() {
        actualReps = Array(repeating: 0, count: actualReps.count)
        actualLoads = Array(repeating: 0, count: actualLoads.count)
        actualRIRs = RIREntry.unsetArray(count: actualRIRs.count)
        usedRestPauseFlags = Array(repeating: false, count: usedRestPauseFlags.count)
        restPausePatternsBySet = Array(repeating: "", count: restPausePatternsBySet.count)
        dropSetPatternsBySet = Array(repeating: "", count: dropSetPatternsBySet.count)
        setFeedbackBySet = Array(repeating: "", count: setFeedbackBySet.count)
        pumpRatingsBySet = Array(repeating: 0, count: pumpRatingsBySet.count)
    }

    /// Role array for `targetSets` back-off rows followed by `topCount` top rows.
    static func roles(backOffs: Int, tops: Int) -> [String] {
        Array(repeating: "", count: max(0, backOffs)) + Array(repeating: topRole, count: max(0, tops))
    }
}

// MARK: - Set drafts

/// What the lifter typed or switched on for a set that has not been logged. It is not evidence of anything: only the session screen reads or
/// writes it (`SessionItem.setDrafts`), it is not backed up or exported, and it goes when the set is logged or skipped. Every field is nil
/// until the lifter touches it, so an untouched field still follows the plan.
struct SetDraft: Codable, Equatable {
    /// The unit the load texts below were typed in.
    var unit: String?
    /// The Load field's text, and the load (lb) it stood for. "" = the lifter emptied the field.
    var loadText: String?
    var load: Double?
    var repsText: String?
    var reps: Int?
    var rir: Int?
    var restPause: Bool?
    var restPausePattern: String?
    var dropSet: Bool?
    var drops: [Drop]?

    struct Drop: Codable, Equatable {
        var load: String
        var reps: String
    }

    var isEmpty: Bool {
        loadText == nil && repsText == nil && rir == nil && restPause == nil && restPausePattern == nil && dropSet == nil && drops == nil
    }

    /// The stored form: drafts keyed by set index (1-based). nil when there is none.
    static func encode(_ drafts: [Int: SetDraft]) -> Data? {
        guard !drafts.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(Dictionary(uniqueKeysWithValues: drafts.map { ("\($0.key)", $0.value) }))
    }

    static func decode(_ data: Data?) -> [Int: SetDraft] {
        guard let data, let stored = try? JSONDecoder().decode([String: SetDraft].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, value) } })
    }
}

extension Session {
    /// Every session with its items in the same query, for a pass that reads the items of all of them. Which sessions come
    /// back, and in what order, is what the plain fetch gives.
    static func everyWithItems(sortBy: [SortDescriptor<Session>] = []) -> FetchDescriptor<Session> {
        var descriptor = FetchDescriptor<Session>(sortBy: sortBy)
        descriptor.relationshipKeyPathsForPrefetching = [\.items]
        return descriptor
    }

    /// Finished or skipped: what was typed and never logged is dropped.
    func clearSetDrafts() {
        for item in items where item.setDrafts != nil { item.setDrafts = nil }
    }
}

// MARK: - SetLog

@Model
final class SetLog {
    // Sync-safe identity (optional for migration safety)
    var id: UUID?
    var createdAt: Date?
    var updatedAt: Date?

    var setNumber: Int
    var targetReps: Int
    var targetRIR: Int
    var targetLoad: Double
    var actualReps: Int
    var actualRIR: Int
    var actualLoad: Double

    init(
        id: UUID? = UUID(),
        createdAt: Date? = Date(),
        updatedAt: Date? = Date(),

        setNumber: Int,
        targetReps: Int,
        targetRIR: Int,
        targetLoad: Double,
        actualReps: Int,
        actualRIR: Int,
        actualLoad: Double
    ) {
        self.id = id
        self.createdAt = createdAt
        self.updatedAt = updatedAt

        self.setNumber = setNumber
        self.targetReps = targetReps
        self.targetRIR = targetRIR
        self.targetLoad = targetLoad
        self.actualReps = actualReps
        self.actualRIR = actualRIR
        self.actualLoad = actualLoad
    }
}

// MARK: - SessionStatus display helper

extension SessionStatus {
    var displayTitle: String {
        switch self {
        case .planned:     return "Planned"
        case .inProgress:  return "In Progress"
        case .completed:   return "Completed"
        }
    }
}
/// One definition of "day slot": a day name plus its place among that week's sessions of the same name. Rest today, moved sessions and
/// date edits change a session's weekday but never its slot, so anything that must tell "which Extra Session" or "which Upper A of the
/// week" apart (Apply to future, the Change Program weekday prefill) reads it from here and never from the calendar weekday.
/// Order within the week is `programIndex`, never the date; only a session with no programIndex (old data) falls back to its date,
/// and sorts after those that have one.
struct DaySlot: Hashable {
    /// The trimmed, lowercased dayLabel.
    let label: String
    /// 1-based position among the week's sessions with this label.
    let occurrence: Int

    static func normalized(_ label: String?) -> String { (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    /// The slot of every session of ONE week (same block, same weekIndex), keyed by persistent id.
    static func slots(ofWeek sessions: [Session]) -> [PersistentIdentifier: DaySlot] {
        var seen: [String: Int] = [:]
        var out: [PersistentIdentifier: DaySlot] = [:]
        let ordered = sessions.sorted {
            ($0.programIndex ?? Int.max, $0.date, $0.id?.uuidString ?? "") < ($1.programIndex ?? Int.max, $1.date, $1.id?.uuidString ?? "")
        }
        for s in ordered {
            let label = normalized(s.dayLabel)
            seen[label, default: 0] += 1
            out[s.persistentModelID] = DaySlot(label: label, occurrence: seen[label] ?? 1)
        }
        return out
    }
}

extension Session {
    /// This session's day slot within its block's week (nil without a block).
    var daySlot: DaySlot? {
        guard let meso else { return nil }
        let week = weekIndex
        return DaySlot.slots(ofWeek: meso.sessions.filter { $0.weekIndex == week })[persistentModelID]
    }
}

extension Session {
    /// Day number within the training week (1...N), derived from this session's position
    /// among the sessions of the same meso and `weekInMeso`, in program order (date order for old data). Works for any
    /// block shape (2-, 3-, 4-, 6-day weeks) — no assumption about days per week.
    /// nil when the session has no meso to count within.
    var positionInWeek: Int? {
        guard let meso else { return nil }
        let week = weekIndex
        Self.weekScans += 1
        let sameWeek = Self.weekOrder(meso.sessions.filter { $0.weekIndex == week })
        guard let idx = sameWeek.firstIndex(where: { $0 === self }) else { return nil }
        return idx + 1
    }

    /// A week's sessions in the order their D# counts them. A session's D# is its place in the program's order for that week, so it
    /// FOLLOWS the session through Rest today, Do today, moves, and a completion that overwrites `date`. Only a week where some session
    /// has no programIndex (old data) falls back to date order.
    static func weekOrder(_ week: [Session]) -> [Session] {
        let byProgram = week.allSatisfy { $0.programIndex != nil }
        return week.sorted {
            if byProgram, $0.programIndex != $1.programIndex { return ($0.programIndex ?? 0) < ($1.programIndex ?? 0) }
            if $0.date != $1.date { return $0.date < $1.date }
            if ($0.programIndex ?? 0) != ($1.programIndex ?? 0) { return ($0.programIndex ?? 0) < ($1.programIndex ?? 0) }
            return ($0.id?.uuidString ?? "") < ($1.id?.uuidString ?? "")
        }
    }

    /// `positionInWeek` of every session in `sessions` (all there are), for a screen that names many: each week is sorted once.
    static func positionsInWeek(_ sessions: [Session]) -> [PersistentIdentifier: Int] {
        struct Week: Hashable { let meso: PersistentIdentifier; let week: Int }
        var weeks: [Week: [Session]] = [:]
        for s in sessions { if let meso = s.meso { weeks[Week(meso: meso.persistentModelID, week: s.weekIndex), default: []].append(s) } }
        var out: [PersistentIdentifier: Int] = [:]
        for week in weeks.values {
            for (n, s) in weekOrder(week).enumerated() { out[s.persistentModelID] = n + 1 }
        }
        return out
    }

    /// How many times a week was worked out for one session. Read by History's test.
    nonisolated(unsafe) static var weekScans = 0

    var dayNumberInWeek: Int {
        positionInWeek ?? 1
    }

    var weekDayLabel: String {
        let week = weekIndex

        let dayText: String = {
            if let position = positionInWeek {
                return "D\(position)"
            }

            let weekdayName = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .none)
            _ = weekdayName // keep compiler quiet if you later change this logic

            let calendar = Calendar.current
            let weekday = calendar.component(.weekday, from: date)

            switch weekday {
            case 1: return "D1" // Sunday
            case 2: return "D2" // Monday
            case 3: return "D3" // Tuesday
            case 4: return "D4" // Wednesday
            case 6: return "D5" // Friday
            case 7: return "D6" // Saturday
            case 5: return "Rest"
            default: return "D?"
            }
        }()
        return "W\(week)\(dayText)"
    }
}
extension Session {
    /// True when this session falls in the deload phase of its meso.
    /// Derived from `mesoPhase` (the single source of truth for phase-band
    /// math) so the two can never contradict each other — previously this
    /// compared weekIndex to totalWeeks directly (exact-last-week-only),
    /// which disagreed with mesoPhase's 90%-of-block percentage band for
    /// every meso where the deload band spans more than one week (e.g.
    /// totalWeeks == 10: mesoPhase already says .deload at week 9, but the
    /// old isDeloadWeek required week 10 exactly). See OPEN Q6 in
    /// Tests/DomainTests/TestOpenQuestions.swift.
    var isDeloadWeek: Bool {
        mesoPhase == .deload
    }
}

extension Session {
    /// Meso phase derived from position within the block.
    /// Uses percentage bands so it works for any meso length.
    ///
    /// Wave-based blocks (DUP A/B/C) are the exception for the DELOAD phase: whether a
    /// week is a deload is a fact of its prescription (its items carry waveRaw
    /// "deload"), not of its position. The 90% band would otherwise flag a full-volume
    /// week as deload — week 9 of a 10-week block, and weeks 11-12 of a 12-week block
    /// with no scheduled deload — and MesoPerformanceAnalyzer would drop them from the
    /// verdicts.
    ///
    /// EXACT RULE (non-maintenance blocks), decided per SESSION from its items' waveRaw
    /// (compared case-insensitively; a nil or empty waveRaw casts no vote):
    ///   1. ANY item with waveRaw "deload"            -> .deload   (any, not all)
    ///   2. else ANY item with a wave letter (a/b/c)  -> position band, but .deload is
    ///                                                   capped to .late
    ///   3. else (no item has wave data)              -> position band, unchanged
    ///   (A block the lifter wrote, `meso.scheduledDeload != nil`, follows rules 1 and 2 even though it has no letters: its
    ///   deload week is the one whose items say "deload", and no other week is ever a deload by position.)
    /// So a session mixing deload items with nil-wave items is .deload (the nil-wave items
    /// are ignored, not counted against it), and a session mixing a deload item with letter
    /// items is also .deload. Mixed sessions do not occur in generated blocks (the
    /// materializer stamps every item of a session with the week's wave); they can only come
    /// from hand-added items, which is why the rule is "any" rather than "all": a single
    /// deload-prescribed lift is enough to keep the week out of working-week verdicts.
    /// Maintenance blocks (isMaintenance) always use the position band.
    var mesoPhase: MesoPhase {
        guard let total = meso?.totalWeeks, total > 0 else {
            return .early
        }
        let pct = Double(weekIndex) / Double(total)
        let band: MesoPhase
        switch pct {
        case ..<0.30: band = .early
        case ..<0.70: band = .mid
        case ..<0.90: band = .late
        default:      band = .deload
        }

        guard meso?.isMaintenance != true,
              meso?.scheduledDeload != nil
                || items.contains(where: { WavePrescriptionGuard.isWaveLetter($0.waveRaw) || $0.waveRaw?.lowercased() == "deload" })
        else {
            return band
        }
        if items.contains(where: { $0.waveRaw?.lowercased() == "deload" }) {
            return .deload
        }
        return band == .deload ? .late : band
    }
}

// MARK: - Which rows of an item to show or export

/// Rows of an item that history views and exports include: every planned row (index < targetSets)
/// plus any later row that has logged work. A row past targetSets with a logged set (an extra or
/// top set) is real history and must not drop out.
enum LoggedRowSelection {
    static func indices(targetSets: Int, rowCount: Int, isLogged: (Int) -> Bool) -> [Int] {
        guard rowCount > 0 else { return [] }
        let planned = max(1, targetSets)
        return (0..<rowCount).filter { $0 < planned || isLogged($0) }
    }
}

/// Labels for sessions the lifter adds by hand: "Extra Session", then "Extra Session 2", "Extra Session 3", ... so two added sessions
/// in one block never share a day label (the label is what the card, History and the "vs last time" comparison read). The first free
/// number wins, so a deleted "Extra Session 2" is reused.
enum AddedSessionLabel {
    static let base = "Extra Session"

    /// "Extra Session" or "Extra Session 2": a label the app gave, not one the lifter typed.
    static func isAutomatic(_ label: String) -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), b = base.lowercased()
        return l == b || (l.hasPrefix(b + " ") && Int(l.dropFirst(b.count + 1)) != nil)
    }

    static func next(existing labels: [String?]) -> String {
        let taken = Set(labels.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if !taken.contains(base.lowercased()) { return base }
        var n = 2
        while taken.contains("\(base) \(n)".lowercased()) { n += 1 }
        return "\(base) \(n)"
    }
}

/// How much of the history a piece of work read. Counted in Debug builds only, for the tests that keep it from growing.
enum WorkCounter {
#if DEBUG
    /// Sessions whose items were read to see whether anything was logged.
    nonisolated(unsafe) static var loggedSetReads = 0
    /// Times the sessions before one session were put in order.
    nonisolated(unsafe) static var orderingsBefore = 0
    /// Times every session's items were read to find each lift's sessions.
    nonisolated(unsafe) static var liftIndexings = 0
#endif
}

// MARK: - A lift listed more than once

extension Session {
    /// The rows of one lift (canonical id) in the order the screen lists them.
    func rows(of exerciseId: String) -> [SessionItem] {
        let lift = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        return items.filter { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == lift }
            .sorted { ($0.order, $0.id?.uuidString ?? "") < ($1.order, $1.id?.uuidString ?? "") }
    }

    /// Which of its lift's rows `item` is: 0 for the first, and for a row this session does not hold.
    func position(of item: SessionItem) -> Int {
        rows(of: item.exerciseId).firstIndex { $0 === item } ?? 0
    }
}
