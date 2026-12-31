import Foundation

nonisolated struct BackupSnapshotV1: Codable {
    let version: Int
    let exportedAt: Date

    let appState: AppStateBackupDTO?
    let userProfile: UserProfileBackupDTO?
    let mesoBlocks: [MesoBlockBackupDTO]
    let sessions: [SessionBackupDTO]
    let sessionHistory: [SessionHistoryBackupDTO]
    let exerciseNotes: [ExerciseNoteBackupDTO]
    /// Absent from backups made before custom exercises moved out of UserDefaults: nil, restored as none.
    let customExercises: [CustomExerciseBackupDTO]?

    // Added (backup-completeness fix). Optional so OLD backup files that predate
    // this key still decode: synthesized Codable maps an absent key to nil.
    let user: UserBackupDTO?

    /// Which build wrote the file. Absent in files from older builds: they decode with nil and import as before.
    var metadata: BackupMetadataDTO? = nil
}

// MARK: - Build identity

nonisolated struct BackupMetadataDTO: Codable, Equatable {
    var appVersion: String?
    var build: String?
    var gitCommit: String?
    var gitBranch: String?
    /// The backup file format the writer used. A file whose value is newer than `currentSchemaVersion` was written by a newer
    /// app and may hold data this build does not know.
    var schemaVersion: Int?

    /// The newest backup format this build reads and writes.
    static let currentSchemaVersion = 1

    static func current() -> BackupMetadataDTO {
        BackupMetadataDTO(appVersion: BuildInfo.version, build: BuildInfo.build, gitCommit: BuildInfo.commit,
                          gitBranch: BuildInfo.branch, schemaVersion: currentSchemaVersion)
    }

    /// "Backup from 1.2.2 (1) · abc1234", or nil when the file carries no identity.
    var summaryText: String? {
        let version = [appVersion, build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        let parts = [version.isEmpty ? nil : "Backup from \(version)", gitCommit].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - User

nonisolated struct UserBackupDTO: Codable {
    let createdAt: Date?
    let unitsRaw: String?
    let coachVoiceRaw: String?
    let progressionEnabled: Bool?
}

// MARK: - UserProfile

nonisolated struct UserProfileBackupDTO: Codable {
    let profileId: UUID?
    let createdAt: Date?
    let experienceRaw: String?
    let primaryGoalRaw: String?
    let daysPerWeek: Int?
    let sessionLengthMinutes: Int?
    /// true when the lifter has no session-length limit (the model value is nil). Without this a nil minutes value is
    /// indistinguishable from an old backup that never wrote the key, which restores as 60. Absent = not unlimited.
    var sessionLengthUnlimited: Bool? = nil
    let equipmentProfileRaw: String?
    let injuryFlagRaws: [String]?
    let minLoadIncrement: Double?
    // Q18 cleanup: usesKilograms/unitPreferenceRaw removed from UserProfile.
    // Kept here, still Optional, purely so old backups that have this key
    // still decode without error — BackupSnapshotImporter ignores the
    // decoded value entirely, and BackupSnapshotExporter always writes nil.
    // The load unit is the separate `unitRaw` key below.
    let unitPreferenceRaw: String?
    let bodyWeight: Double?
    // Added (fixed-load exemptions). Optional so OLD backups that predate this key
    // still decode (synthesized Codable maps an absent key to nil); the importer
    // maps nil to UserProfile.defaultExemptExerciseIds (empty: nothing is fixed-load by default).
    var exemptExerciseIds: [String]? = nil
    /// Per-exercise max load (canonical id -> load). nil in old backups: no caps.
    var maxLoadByExercise: [String: Double]? = nil
    /// Per-exercise load step (canonical id -> step). nil in old backups: the default load step applies everywhere.
    var loadStepByExercise: [String: Double]? = nil
    /// Per-exercise base weight (canonical id -> weight, e.g. a Smith bar). nil in old backups: no base.
    var loadBaseByExercise: [String: Double]? = nil
    /// Weekly set-range overrides per muscle ("<muscle>.min"/".max"). nil in old backups: all defaults.
    var muscleSetRanges: [String: Double]? = nil
    // Added (optional birthdate for age-based heart-rate zones). Absent in older backups.
    var birthDateOverride: Date? = nil
    // Added (effort tracking): "simple" | "detailed" | "off". Optional so OLD backups decode with nil = resolved at read time.
    var effortModeRaw: String? = nil
    // Added (equipment preset + checklist). Optional so OLD backups decode with nil: preset derives from
    // equipmentProfileRaw, checklist empty.
    var equipmentPresetRaw: String? = nil
    var equipmentChecklistRaws: [String]? = nil
    // Added (kg support): "lb" | "kg". Optional so OLD backups decode with nil, which means lb. Loads in a backup are
    // always lb; only minLoadIncrement is in this unit.
    var unitRaw: String? = nil
    // Added (kg support): each unit's last increment, and whether the round-planned-loads offer is still open. Optional,
    // so old backups decode with nil (no remembered increment, no open offer).
    var savedIncrementLb: Double? = nil
    var savedIncrementKg: Double? = nil
    var roundOfferPending: Bool? = nil
    // Added (the readiness prompt): "Ask how I'm feeling". Optional so OLD backups decode with nil = on.
    var asksReadiness: Bool? = nil
}

// MARK: - AppState

nonisolated struct AppStateBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let activeMesoStartDate: Date?
    let scheduledNextMesoStartDate: Date?
    let mesoPromptSnoozeUntil: Date?

    let mesoAnchorDate: Date?
    let mesoAnchorDayNumber: Int?

    // appModeRaw was removed from AppState (a dead field: nothing read or wrote it). Kept here, optional, purely so
    // old backups that carry the key still decode; the importer ignores it and the exporter never writes it.
    var appModeRaw: String? = nil
    // Added (warm-up card preference). Optional so OLD backups decode with nil: the device keeps its own setting.
    var warmupHidden: Bool? = nil
}

// MARK: - MesoBlock

nonisolated struct MesoBlockBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let name: String
    let startDate: Date
    let statusRaw: String
    let notes: String?

    // Added (backup-completeness fix). Optional so OLD backups decode with nil.
    let totalWeeks: Int?
    let isMaintenance: Bool?
    /// Added (meso comparison). nil in old backups.
    var previousMesoId: UUID? = nil
    /// Added (blocks the lifter wrote). nil in old backups and for generated blocks.
    var scheduledDeload: Bool? = nil
    /// Added (the block's rest pattern, days between training days). nil in old backups and when unknown.
    var dayGaps: [Int]? = nil
    /// Added (Fixed days / Flexible). nil in old backups and for Fixed days never chosen.
    var scheduleStyle: String? = nil
    /// Added (no same body half on back-to-back days). nil in old backups and when off.
    var noBackToBackHalves: Bool? = nil
    /// Added (repeated swap answered No). nil in old backups and when none.
    var declinedSwaps: [String]? = nil
}

// MARK: - Session

nonisolated struct SessionBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let mesoBlockId: UUID?

    let date: Date
    let statusRaw: String
    let completedAt: Date?

    let readinessStars: Int
    // Added (backup-completeness fix). Optional so OLD backups decode with nil.
    let readinessRaw: String?
    let sessionNotes: String?

    let weekInMeso: Int?
    let dayLabel: String?
    let programIndex: Int?
    // Added with the insert-deload feature. Optional so OLD backups decode with nil.
    var insertedDeload: Bool? = nil
    // Added with plannedDate (analytics foundation). Optional so OLD backups decode with nil.
    var plannedDate: Date? = nil
    var plannedDateExact: Bool? = nil
    // Added with the overdue-session Skip action. Optional so OLD backups decode with nil (not skipped).
    var skippedAt: Date? = nil
    // Added with the readiness prompt. Optional so OLD backups decode with nil (never answered / no constraint).
    var readinessReasonsRaw: [String]? = nil
    var shortOnTime: Bool? = nil
    // Added with "Reduced session". Optional so OLD backups decode with nil (a normal session).
    var isReduced: Bool? = nil
    // Added with the recap duration. Optional so OLD backups decode with nil.
    var startedAt: Date? = nil

    let hkWorkoutUUID: String?
    let hkWorkoutStart: Date?
    let hkWorkoutEnd: Date?
    let hkDuration: Double
    let hkActiveCalories: Double
    let hkTotalCalories: Double
    let hkAvgHeartRate: Double
    let hkMaxHeartRate: Double

    let hkZone1Seconds: Double
    let hkZone2Seconds: Double
    let hkZone3Seconds: Double
    let hkZone4Seconds: Double
    let hkZone5Seconds: Double

    let hkHeartRateSeriesBPM: [Double]
    let hkHeartRateSeriesStepSeconds: Double

    let hkPostWorkoutHeartRateBPM: [Double]
    let hkPostWorkoutHeartRateStepSeconds: Double
    /// Optional so older backups decode with nil.
    var hkGraphComplete: Bool? = nil
    var hkRecoveryComplete: Bool? = nil
    /// Optional so older backups decode with nil.
    var hkRecoverySampleCount: Int? = nil
    /// Optional so older backups decode with nil (never touched by hand); older builds ignore it.
    var hkWorkoutSetByHand: Bool? = nil
    var hkRecoveryStartBPM: Double? = nil
    var hkRecoveryLaterBPM: Double? = nil
    var hkRecoveryLaterSeconds: Double? = nil

    let items: [SessionItemBackupDTO]
}

// MARK: - SessionItem

nonisolated struct SessionItemBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let order: Int
    let exerciseId: String
    // Added (backup-completeness fix). Optional so OLD backups decode with nil.
    let exerciseNameSnapshot: String?

    let targetReps: Int
    let targetSets: Int
    let targetRIR: Int
    let suggestedLoad: Double

    let waveRaw: String?
    let priorityRaw: String?

    let setMin: Int?
    let setMax: Int?

    let repMin: Int?
    let repMax: Int?

    let targetRIRMin: Int?
    let targetRIRMax: Int?

    let intensifierRaw: String?
    let intensifierNotes: String?
    let prescriptionNotes: String?

    let plannedRepsBySet: [Int]
    let plannedLoadsBySet: [Double]
    let plannedRIRsBySet: [Int]

    let actualReps: [Int]
    let actualLoads: [Double]
    let actualRIRs: [Int]
    let usedRestPauseFlags: [Bool]
    let restPausePatternsBySet: [String]
    /// Absent from backups made before drop sets were exported: nil, restored as none.
    let dropSetPatternsBySet: [String]?
    let setFeedbackBySet: [String]?
        let pumpRatingsBySet: [Int]?

    let isCompleted: Bool
    let isPR: Bool

    let coachNote: String?
    let loadOverrideReasonRaw: String?
    let nextSuggestedLoad: Double?

    // Added (Cut 3 write-back). Optional so OLD backups decode with nil → false.
    let planEdited: Bool?

    let logs: [SetLogBackupDTO]

    // Added (top set). Optional so OLD backups decode with nil: an item without them has no top set.
    var setRolesBySet: [String]? = nil
    var topRepMin: Int? = nil
    var topRepMax: Int? = nil
    var topRIR: Int? = nil

    // Added (prescribed set count). Optional so OLD backups decode with nil: effectivePrescribedSets == targetSets.
    var prescribedSets: Int? = nil

    // Added (1.4): a planned load has been written since block setup. Optional so OLD backups decode with nil.
    var loadEverWritten: Bool? = nil

    // Added (1.4): when a swap or Replace sized the load. Absent when unset, and in old backups.
    var loadSizedAt: Date? = nil

    // Added (1.4): the per-exercise session note. Optional so OLD backups decode with nil.
    var sessionNote: String? = nil

    // Added (1.4): the lift the session screen's Swap replaced on this item. Absent when unset, and in old backups; older builds
    // ignore the key.
    var replacedExerciseId: String? = nil

    // Added (1.4): what the opening load was sized to and from. Absent when unset, and in old backups; older builds ignore the key.
    var sized: SizedRecord? = nil
}

// MARK: - SetLog

nonisolated struct SetLogBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let setNumber: Int
    let targetReps: Int
    let targetRIR: Int
    let targetLoad: Double
    let actualReps: Int
    let actualRIR: Int
    let actualLoad: Double
}

// MARK: - SessionHistory

nonisolated struct SessionHistoryBackupDTO: Codable {
    let date: Date
    let weekIndex: Int
    let title: String
    let subtitle: String
    let totalExercises: Int
    let totalSets: Int
    let totalVolume: Double
    let exercises: [SessionHistoryExerciseBackupDTO]

    // Added: previously dropped on round-trip.
    let mechanicalLoad: Double?
    let sessionId: UUID?
    let dayLabelSnapshot: String?
    let mesoBlockId: UUID?
    let mesoBlockNameSnapshot: String?
}

nonisolated struct SessionHistoryExerciseBackupDTO: Codable {
    let name: String
    let primaryMuscle: String?
    let sets: Int
    let reps: Int
    let volume: Double
    /// Position within the session. nil in a backup written before it existed: the array index is the best available order.
    var order: Int? = nil
}

// MARK: - ExerciseNote

nonisolated struct ExerciseNoteBackupDTO: Codable {
    let id: UUID?
    let createdAt: Date?
    let updatedAt: Date?

    let exerciseId: String
    let note: String
}

// MARK: - CustomExercise

nonisolated struct CustomExerciseBackupDTO: Codable {
    let id: String
    let name: String
    let primaryMuscleRaw: String
    /// nil = not decided (old backups always carry a value).
    let isCompound: Bool?
    let createdAt: Date
    let isBodyweight: Bool?
    /// Analytics fine-muscle mapping. Absent in old backups: not mapped.
    var fineMuscleRaw: String? = nil
    var fineSecondaryShares: [String: Double]? = nil
}
