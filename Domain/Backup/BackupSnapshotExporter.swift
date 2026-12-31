import Foundation
import SwiftData

nonisolated struct BackupSnapshotExportResult {
    let url: URL
    let mesoBlockCount: Int
    let sessionCount: Int
    let sessionHistoryCount: Int
    let exerciseNoteCount: Int
    let customExerciseCount: Int
}

/// An export a piece of app code makes for ITS OWN use (a snapshot, a digest, an automatic backup, a legacy-store copy): written to a directory
/// created for this one export, under a name with the timestamp AND a UUID. Nothing else ever writes there, so two exports in the same second
/// (internal or the user's own Export button, whose name is unchanged) can never overwrite, move or delete each other's file. The creator removes
/// `directory` (the whole directory it made, never a path it did not create) when it is done.
nonisolated struct InternalExport {
    let result: BackupSnapshotExportResult
    let directory: URL
    var url: URL { result.url }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

enum BackupSnapshotExporter {
    nonisolated private static let exportNamePrefix = "ElitePerformance_Backup_v1_"

    /// Removes the export directories of `purpose` that an earlier run left behind (it was killed before removing its own). Only
    /// for launch, before this run has made any export. Only a directory named as `exportInternal` names them, holding nothing
    /// but an export and the hidden file of a write that was cut off, is touched.
    static func removeLeftoverExports(purpose: String, in root: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        let prefix = "ep_\(purpose)_"
        let found = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for url in found where url.lastPathComponent.hasPrefix(prefix)
            && UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil {
            guard let held = try? fm.contentsOfDirectory(atPath: url.path),          // fails for a plain file
                  held.allSatisfy({ $0.hasPrefix(exportNamePrefix) || $0.hasPrefix(".") }) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// `purpose` names the directory ("snapshot", "digest", "auto", "legacy") so a leftover is recognisable.
    nonisolated static func exportInternal(modelContext: ModelContext, purpose: String, metadata: BackupMetadataDTO = .current()) throws -> InternalExport {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ep_\(purpose)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let stamp = DateFormatter(); stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let name = "\(exportNamePrefix)\(stamp.string(from: Date()))_\(UUID().uuidString).json"
            let result = try exportFullBackupJSON(modelContext: modelContext, metadata: metadata, directory: directory, fileName: name)
            return InternalExport(result: result, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)       // the directory this call just made
            throw error
        }
    }

    nonisolated static func exportFullBackupJSON(modelContext: ModelContext, metadata: BackupMetadataDTO = .current(), directory: URL = FileManager.default.temporaryDirectory, fileName: String? = nil) throws -> BackupSnapshotExportResult {
        let appState = try modelContext.fetch(FetchDescriptor<AppState>()).first

        let mesoBlocks = try modelContext.fetch(
            FetchDescriptor<MesoBlock>(sortBy: [SortDescriptor(\.startDate, order: .forward)])
        )

        let sessions = try modelContext.fetch(
            FetchDescriptor<Session>(sortBy: [SortDescriptor(\.date, order: .forward)])
        )

        let sessionHistory = try modelContext.fetch(
            FetchDescriptor<SessionHistory>(sortBy: [SortDescriptor(\.date, order: .forward)])
        )

        let exerciseNotes = try modelContext.fetch(
            FetchDescriptor<ExerciseNote>(sortBy: [SortDescriptor(\.exerciseId, order: .forward)])
        )

        let customExercises = try modelContext.fetch(
            FetchDescriptor<CustomExercise>(sortBy: [SortDescriptor(\.createdAt, order: .forward), SortDescriptor(\.id, order: .forward)])
        )

        let userProfile = try modelContext.fetch(FetchDescriptor<UserProfile>()).first

        let user = try modelContext.fetch(FetchDescriptor<User>()).first

        let snapshot = BackupSnapshotV1(
            version: 1,
            exportedAt: Date(),
            appState: appState.map {
                AppStateBackupDTO(
                    id: $0.id,
                    createdAt: $0.createdAt,
                    updatedAt: $0.updatedAt,
                    activeMesoStartDate: $0.activeMesoStartDate,
                    scheduledNextMesoStartDate: $0.scheduledNextMesoStartDate,
                    mesoPromptSnoozeUntil: $0.mesoPromptSnoozeUntil,
                    mesoAnchorDate: $0.mesoAnchorDate,
                    mesoAnchorDayNumber: $0.mesoAnchorDayNumber,
                    warmupHidden: $0.warmupHidden
                )
            },
            userProfile: userProfile.map {
                UserProfileBackupDTO(
                    profileId: $0.profileId,
                    createdAt: $0.createdAt,
                    experienceRaw: $0.experienceRaw,
                    primaryGoalRaw: $0.primaryGoalRaw,
                    daysPerWeek: $0.daysPerWeek,
                    sessionLengthMinutes: $0.sessionLengthMinutes,
                    sessionLengthUnlimited: $0.sessionLengthMinutes == nil ? true : nil,
                    equipmentProfileRaw: $0.equipmentProfileRaw,
                    injuryFlagRaws: $0.injuryFlagRaws,
                    minLoadIncrement: $0.minLoadIncrement,
                    // Q18 cleanup: UserProfile.unitPreferenceRaw no longer
                    // exists — the DTO field stays (Optional already) so old
                    // app versions importing a new export still decode fine.
                    // The load unit travels in `unitRaw`.
                    unitPreferenceRaw: nil,
                    bodyWeight: $0.bodyWeight,
                    exemptExerciseIds: $0.exemptExerciseIds,
                    maxLoadByExercise: $0.maxLoadByExerciseStored,
                    loadStepByExercise: $0.loadStepByExerciseStored,
                    loadBaseByExercise: $0.loadBaseByExerciseStored,
                    muscleSetRanges: $0.muscleSetRangesStored,
                    birthDateOverride: $0.birthDateOverride,
                    effortModeRaw: $0.effortModeRaw,
                    equipmentPresetRaw: $0.equipmentPresetRaw,
                    equipmentChecklistRaws: $0.equipmentChecklistRaws,
                    unitRaw: $0.unitRaw,
                    savedIncrementLb: $0.savedIncrementLb,
                    savedIncrementKg: $0.savedIncrementKg,
                    roundOfferPending: $0.roundOfferPending,
                    asksReadiness: $0.asksReadiness
                )
            },
            mesoBlocks: mesoBlocks.map { block in
                MesoBlockBackupDTO(
                    id: block.id,
                    createdAt: block.createdAt,
                    updatedAt: block.updatedAt,
                    name: block.name,
                    startDate: block.startDate,
                    statusRaw: block.status.rawValue,
                    notes: block.notes,
                    totalWeeks: block.totalWeeks,
                    isMaintenance: block.isMaintenance,
                    previousMesoId: block.previousMesoId,
                    scheduledDeload: block.scheduledDeload,
                    dayGaps: block.dayGaps,
                    scheduleStyle: block.scheduleStyle,
                    noBackToBackHalves: block.noBackToBackHalves,
                    declinedSwaps: block.declinedSwaps
                )
            },
            sessions: sessions.map { session in
                SessionBackupDTO(
                    id: session.id,
                    createdAt: session.createdAt,
                    updatedAt: session.updatedAt,
                    mesoBlockId: session.meso?.id,
                    date: session.date,
                    statusRaw: session.status.rawValue,
                    completedAt: session.completedAt,
                    readinessStars: session.readinessStars,
                    readinessRaw: session.readinessRaw,
                    sessionNotes: session.sessionNotes,
                    weekInMeso: session.weekInMeso,
                    dayLabel: session.dayLabel, programIndex: session.programIndex,
                    insertedDeload: session.insertedDeload,
                    plannedDate: session.plannedDate,
                    plannedDateExact: session.plannedDateExact,
                    skippedAt: session.skippedAt,
                    readinessReasonsRaw: session.readinessReasonsRaw,
                    shortOnTime: session.shortOnTime,
                    isReduced: session.isReduced,
                    startedAt: session.startedAt,
                    hkWorkoutUUID: session.hkWorkoutUUID,
                    hkWorkoutStart: session.hkWorkoutStart,
                    hkWorkoutEnd: session.hkWorkoutEnd,
                    hkDuration: session.hkDuration,
                    hkActiveCalories: session.hkActiveCalories,
                    hkTotalCalories: session.hkTotalCalories,
                    hkAvgHeartRate: session.hkAvgHeartRate,
                    hkMaxHeartRate: session.hkMaxHeartRate,
                    hkZone1Seconds: session.hkZone1Seconds,
                    hkZone2Seconds: session.hkZone2Seconds,
                    hkZone3Seconds: session.hkZone3Seconds,
                    hkZone4Seconds: session.hkZone4Seconds,
                    hkZone5Seconds: session.hkZone5Seconds,
                    hkHeartRateSeriesBPM: session.hkHeartRateSeriesBPM,
                    hkHeartRateSeriesStepSeconds: session.hkHeartRateSeriesStepSeconds,
                    hkPostWorkoutHeartRateBPM: session.hkPostWorkoutHeartRateBPM,
                    hkPostWorkoutHeartRateStepSeconds: session.hkPostWorkoutHeartRateStepSeconds,
                    hkGraphComplete: session.hkGraphComplete,
                    hkRecoveryComplete: session.hkRecoveryComplete,
                    hkRecoverySampleCount: session.hkRecoverySampleCount,
                    hkWorkoutSetByHand: session.hkWorkoutSetByHand,
                    hkRecoveryStartBPM: session.hkRecoveryStartBPM,
                    hkRecoveryLaterBPM: session.hkRecoveryLaterBPM,
                    hkRecoveryLaterSeconds: session.hkRecoveryLaterSeconds,
                    items: session.items
                        .sorted { $0.order < $1.order }
                        .map { item in
                            SessionItemBackupDTO(
                                id: item.id,
                                createdAt: item.createdAt,
                                updatedAt: item.updatedAt,
                                order: item.order,
                                exerciseId: item.exerciseId,
                                exerciseNameSnapshot: item.exerciseNameSnapshot,
                                targetReps: item.targetReps,
                                targetSets: item.targetSets,
                                targetRIR: item.targetRIR,
                                suggestedLoad: item.suggestedLoad,
                                waveRaw: item.waveRaw,
                                priorityRaw: item.priorityRaw,
                                setMin: item.setMin,
                                setMax: item.setMax,
                                repMin: item.repMin,
                                repMax: item.repMax,
                                targetRIRMin: item.targetRIRMin,
                                targetRIRMax: item.targetRIRMax,
                                intensifierRaw: item.intensifierRaw,
                                intensifierNotes: item.intensifierNotes,
                                prescriptionNotes: item.prescriptionNotes,
                                plannedRepsBySet: item.plannedRepsBySet,
                                plannedLoadsBySet: item.plannedLoadsBySet,
                                plannedRIRsBySet: item.plannedRIRsBySet,
                                actualReps: item.actualReps,
                                actualLoads: item.actualLoads,
                                actualRIRs: item.actualRIRs,
                                usedRestPauseFlags: item.usedRestPauseFlags,
                                restPausePatternsBySet: item.restPausePatternsBySet,
                                                                dropSetPatternsBySet: item.dropSetPatternsBySet,
                                                                setFeedbackBySet: item.setFeedbackBySet,
                                                                pumpRatingsBySet: item.pumpRatingsBySet,
                                isCompleted: item.isCompleted,
                                isPR: item.isPR,
                                coachNote: item.coachNote,
                                loadOverrideReasonRaw: item.loadOverrideReasonRaw,
                                nextSuggestedLoad: item.nextSuggestedLoad,
                                planEdited: item.planEdited,
                                logs: item.logs.sorted { $0.setNumber < $1.setNumber }.map { log in
                                    SetLogBackupDTO(
                                        id: log.id,
                                        createdAt: log.createdAt,
                                        updatedAt: log.updatedAt,
                                        setNumber: log.setNumber,
                                        targetReps: log.targetReps,
                                        targetRIR: log.targetRIR,
                                        targetLoad: log.targetLoad,
                                        actualReps: log.actualReps,
                                        actualRIR: log.actualRIR,
                                        actualLoad: log.actualLoad
                                    )
                                },
                                setRolesBySet: item.setRolesBySet,
                                topRepMin: item.topRepMin,
                                topRepMax: item.topRepMax,
                                topRIR: item.topRIR,
                                prescribedSets: item.prescribedSets,
                                loadEverWritten: item.loadEverWritten,
                                loadSizedAt: item.loadSizedAt,
                                sessionNote: item.sessionNote,
                                replacedExerciseId: item.replacedExerciseId,
                                sized: item.sizedRecord
                            )
                        }
                )
            },
            sessionHistory: sessionHistory.map { history in
                SessionHistoryBackupDTO(
                    date: history.date,
                    weekIndex: history.weekIndex,
                    title: history.title,
                    subtitle: history.subtitle,
                    totalExercises: history.totalExercises,
                    totalSets: history.totalSets,
                    totalVolume: history.totalVolume,
                    exercises: history.orderedExercises.map { exercise in
                        SessionHistoryExerciseBackupDTO(
                            name: exercise.name,
                            primaryMuscle: exercise.primaryMuscle,
                            sets: exercise.sets,
                            reps: exercise.reps,
                            volume: exercise.volume,
                            order: exercise.order
                        )
                    },
                    mechanicalLoad: history.mechanicalLoad,
                    sessionId: history.sessionId,
                    dayLabelSnapshot: history.dayLabelSnapshot,
                    mesoBlockId: history.mesoBlockId,
                    mesoBlockNameSnapshot: history.mesoBlockNameSnapshot
                )
            },
            exerciseNotes: exerciseNotes.map { note in
                ExerciseNoteBackupDTO(
                    id: note.id,
                    createdAt: note.createdAt,
                    updatedAt: note.updatedAt,
                    exerciseId: note.exerciseId,
                    note: note.note
                )
            },
            customExercises: customExercises.map { ex in
                CustomExerciseBackupDTO(
                    id: ex.id,
                    name: ex.name,
                    primaryMuscleRaw: ex.primaryMuscleRaw,
                    isCompound: ex.isCompound,
                    createdAt: ex.createdAt,
                    isBodyweight: ex.isBodyweight,
                    fineMuscleRaw: ex.fineMuscleRaw,
                    fineSecondaryShares: ex.fineSecondaryShares
                )
            },
            user: user.map {
                UserBackupDTO(
                    createdAt: $0.createdAt,
                    unitsRaw: $0.unitsRaw,
                    coachVoiceRaw: $0.coachVoiceRaw,
                    progressionEnabled: $0.progressionEnabled
                )
            },
            metadata: metadata
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let data = try encoder.encode(snapshot)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        // The default (user-facing) name is per second: "ElitePerformance_Backup_v1_2026-11-28_18-52-06.json". Internal exports pass their own.
        let filename = fileName ?? "ElitePerformance_Backup_v1_\(formatter.string(from: Date())).json"
        let url = directory.appendingPathComponent(filename)

        try data.write(to: url, options: .atomic)

        return BackupSnapshotExportResult(
            url: url,
            mesoBlockCount: mesoBlocks.count,
            sessionCount: sessions.count,
            sessionHistoryCount: sessionHistory.count,
            exerciseNoteCount: exerciseNotes.count,
            customExerciseCount: customExercises.count
        )
    }
}
