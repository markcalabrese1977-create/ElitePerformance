// Domain/Logic/ProgramGenerator.swift
import Foundation
import SwiftData

/// Retained for load anchoring only.
/// seedInitialProgram() has been replaced by DUPProgramSeeder + catalog templates.
enum ProgramGenerator {

    /// Seed suggested loads for all sessions in a newly created meso block by
    /// reading e1RM directly from prior session history (decay-weighted).
    ///
    /// This is a one-time, read-from-history anchoring operation, not an
    /// ongoing carry-forward/progression decision, so it deliberately does
    /// NOT route through LoadProjectionService.project(). That function's
    /// deload guard (added for PlanMemoryEngine's carry-forward, to stop
    /// maintenance items from being progressively overloaded) would
    /// otherwise unconditionally return nil here too: every maintenance item
    /// is seeded with waveRaw == "deload", so every call would be silently
    /// defeated, leaving suggestedLoad at 0 regardless of how much real
    /// history exists. The guard is correct for its intended caller; this
    /// caller just shouldn't have been going through it.
    ///
    /// Mirrors MaintenanceProgramSeeder.anchorLoadsFromFullHistory's
    /// direct-history approach, used by the sibling Path-B seeding flow.
    /// The load an opening or maintenance item is anchored at: the decay-weighted best set of each session of `sessions`, at the
    /// item's reps and RIR, rounded to the lifter's step. nil with nothing to size from. `sessions` excludes maintenance blocks.
    static func maintenanceLoad(for exerciseId: String, reps targetReps: Int, rir: Int, in sessions: [Session], profile: UserProfile?,
                                referenceDate: Date = Date()) -> Double? {
        maintenanceSizing(for: exerciseId, reps: targetReps, rir: rir, in: sessions, profile: profile, referenceDate: referenceDate)?.load
    }

    /// `maintenanceLoad` with the newest of the best sets it blended, for the record of a written load.
    static func maintenanceSizing(for exerciseId: String, reps targetReps: Int, rir: Int, in sessions: [Session], profile: UserProfile?,
                                  referenceDate: Date = Date()) -> (load: Double, date: Date, setLoad: Double, setReps: Int)? {
        let unit = profile?.loadUnit ?? .lb
        let canonicalId = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        let candidates = sessions.compactMap { s -> (e1rm: Double, date: Date, load: Double, reps: Int)? in
            guard let match = s.items.first(where: {
                ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == canonicalId
            }) else { return nil }

            let setCount = min(match.actualLoads.count, match.actualReps.count)
            guard setCount > 0 else { return nil }

            var bestE1RM = 0.0, bestLoad = 0.0, bestReps = 0
            for idx in 0..<setCount {
                let reps = match.actualReps[idx]
                guard reps > 0 else { continue }
                let load = E1RMCalculator.effectiveLoad(
                    actualLoad: match.actualLoads[idx],
                    exerciseId: match.exerciseId,
                    bodyWeight: profile?.bodyWeight
                )
                guard load > 0 else { continue }
                let e1rm = E1RMCalculator.e1RM(load: load, reps: reps)
                if e1rm > bestE1RM { bestE1RM = e1rm; bestLoad = match.actualLoads[idx]; bestReps = reps }
            }
            guard bestE1RM > 0 else { return nil }
            return (e1rm: bestE1RM, date: s.date, load: bestLoad, reps: bestReps)
        }
        guard !candidates.isEmpty else { return nil }

        let decayWeighted = E1RMCalculator.decayWeightedE1RM(from: candidates.map { ($0.e1rm, $0.date) }, referenceDate: referenceDate)
        guard decayWeighted > 0 else { return nil }

        let rawLoad = E1RMCalculator.load(for: decayWeighted, reps: targetReps, targetRIR: rir)
        let anchored = UserProfile.clampedLoad(
            E1RMCalculator.rounded(rawLoad, increment: UserProfile.loadStep(for: exerciseId, profile: profile, unit: unit), unit: unit),
            exerciseId: exerciseId, profile: profile
        )
        guard anchored > 0, let newest = candidates.max(by: { $0.date < $1.date }) else { return nil }
        return (anchored, newest.date, newest.load, newest.reps)
    }

    static func anchorLoadsForNewMeso(mesoBlock: MesoBlock, context: ModelContext, savesWhenDone: Bool = true) {
        let profileDescriptor = FetchDescriptor<UserProfile>()
        let profile = try? context.fetch(profileDescriptor).first
        let customExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []

        let allSessionsDescriptor = FetchDescriptor<Session>(
            sortBy: [SortDescriptor(\Session.date, order: .forward)]
        )
        guard let allSessions = try? context.fetch(allSessionsDescriptor) else { return }

        let mesoSessionIDs = Set(mesoBlock.sessions.map { $0.persistentModelID })
        // Excludes maintenance-block sessions from the anchoring pool — they're
        // deliberately lighter (RIR 3-4, higher reps) and shouldn't drag the
        // decay-weighted average down. Does NOT exclude a regular meso's own deload
        // week — that's a separate, deferred issue (see roadmap).
        let historicalSessions = allSessions.filter {
            !mesoSessionIDs.contains($0.persistentModelID) && $0.meso?.isMaintenance != true
        }

        for session in mesoBlock.sessions.sorted(by: { $0.date < $1.date }) {
            for item in session.items {
                guard item.suggestedLoad == 0 else { continue }
                guard !ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises) else { continue }

                guard let sized = maintenanceSizing(for: item.exerciseId, reps: item.targetReps, rir: item.targetRIR,
                                                    in: historicalSessions, profile: profile) else { continue }
                let anchored = sized.load

                item.sizedRecord = SizedRecord(exerciseId: item.exerciseId, backOff: SizedRecord.Row(
                    load: anchored, rule: "anchor", sourceDate: sized.date, sourceLoad: sized.setLoad, sourceReps: sized.setReps))
                item.suggestedLoad = anchored
                item.plannedLoadsBySet = Array(
                    repeating: anchored,
                    count: max(item.plannedLoadsBySet.count, item.targetSets)
                )
            }
        }

        if savesWhenDone { try? context.save() }
    }
}
