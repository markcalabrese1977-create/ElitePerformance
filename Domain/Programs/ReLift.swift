import Foundation
import SwiftData

/// The loads an item takes when its lift changes. The slot keeps its sets, reps, RIR, roles and bands; only the load is the new
/// lift's. Swap (session screen) and Replace exercise (Program tab) both read it.
///
/// - Back-off rows: the newer of the last working load (`LoadProjectionService.lastWorkingLoad`) and the load `OpeningLoad` sizes
///   from the recent best, by the date of the session each comes from. When both come from the same session the load is used as
///   lifted if that session's reps are inside the slot's rep band, and sized to the slot's reps and RIR if they are not.
/// - Item of a maintenance block: `ProgramGenerator.maintenanceLoad`, the rule the block's loads are anchored by, never above the last
///   working load. No top load.
/// - Deload item: `DeloadRule.sizing`, the rule deload items are sized by. No top load.
/// - Top rows: `OpeningLoad` at the top spec, from past top sets. Never the back-off load.
/// - Nothing to size from: nil, and the row is left empty (Log asks for a load). A bodyweight lift is always nil.
enum ReLift {

    /// How far back "recent" reaches for the best set; with nothing that recent, `OpeningLoad` reads all history.
    static let recentDays = 42

    struct Loads: Equatable {
        var backOff: Double?
        var top: Double?

        /// The load of one row; 0 is empty.
        func load(isTop: Bool) -> Double { (isTop ? top : backOff) ?? 0 }
    }

    /// What one plan over many sessions reads once and works out once: targets with the same history and slot share the answer.
    /// Good for one replacement lift, one `now` and one unchanged store.
    final class Memo {
        fileprivate var sessions: [Session]?
        fileprivate var ratings: [Int: Bool] = [:]
        fileprivate var last: [String: (load: Double, session: Session)?] = [:]
        fileprivate var sized: [String: OpeningLoad.Sizing] = [:]
    }

    static func loads(to exerciseId: String, for item: SessionItem, in session: Session, context: ModelContext,
                      now: Date, calendar: Calendar = .current, memo: Memo = Memo()) -> Loads {
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        if ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: custom) { return Loads() }
        let profile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        let all = memo.sessions ?? (try? context.fetch(FetchDescriptor<Session>())) ?? []
        memo.sessions = all
        func kept(_ load: Double) -> Double? {
            let value = UserProfile.clampedLoad(load, exerciseId: exerciseId, profile: profile, customExercises: custom)
            return value > 0 ? value : nil
        }

        // Before the deload test: maintenance items carry the deload tag.
        if session.meso?.isMaintenance == true {
            let history = all.filter { $0.meso?.isMaintenance != true && $0.persistentModelID != session.persistentModelID }
            let load = ProgramGenerator.maintenanceLoad(for: exerciseId, reps: item.targetReps, rir: item.targetRIR, in: history,
                                                        profile: profile, referenceDate: now)
            let before = all.filter { $0.status == .completed && $0.date < session.date }.count
            let key = "maintenance|\(before)"
            let last: (load: Double, session: Session)?
            if let cached = memo.last[key] {
                last = cached
            } else {
                last = LoadProjectionService.lastWorkingLoad(for: exerciseId, currentSession: session, context: context, customExercises: custom)
                memo.last[key] = .some(last)
            }
            return Loads(backOff: load.map { min($0, last?.load ?? $0) }.flatMap(kept))
        }

        if item.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() == "deload" || session.insertedDeload == true {
            let sizing = DeloadRule.sizing(exerciseId: exerciseId, repMin: item.repMin ?? item.targetReps, in: all, profile: profile,
                                           unit: profile?.loadUnit ?? .lb, customExercises: custom, referenceDate: now)
            return Loads(backOff: sizing.basis == .noHistory ? nil : kept(sizing.load))
        }

        let today = calendar.startOfDay(for: now)
        let history = all.filter { $0.status == .completed && $0.date < session.date && $0.persistentModelID != session.persistentModelID }
        let recentStart = calendar.date(byAdding: .day, value: -recentDays, to: today) ?? today
        let recent = history.filter { $0.date >= recentStart }
        // Completed sessions earlier than this one: two targets with the same count see the same history.
        let seen = history.count
        let lastDone = history.filter(\.countsAsPerformance).max { $0.date < $1.date }
        let allZero = memo.ratings[seen]
            ?? CoachingEngine.lifterRatingsUninformative(asOf: lastDone, allSessions: history, policy: .shipped)
        memo.ratings[seen] = allZero
        let settings = OpeningLoad.Settings(profile: profile, customExercises: custom, effortOff: EffortTracking.mode == .off,
                                            ratingsAllZero: allZero, referenceDate: today)
        func opening(reps: Int, rir: Int, role: WorkingSetFilter.Role) -> OpeningLoad.Sizing {
            let key = "\(seen)|\(reps)|\(rir)|\(role)"
            let sizing = memo.sized[key] ?? OpeningLoad.size(for: exerciseId, goalReps: reps, targetRIR: rir, role: role, verdict: nil,
                                                             previousBlock: recent, history: history, blockStart: today, settings: settings)
            memo.sized[key] = sizing
            return sizing
        }

        // `lastWorkingLoad` reads the session for its date and its wave letter only.
        let wave = session.items.sorted { $0.order < $1.order }
            .compactMap { $0.waveRaw?.trimmingCharacters(in: .whitespaces).lowercased() }.first { !$0.isEmpty } ?? ""
        let last = memo.last["\(seen)|\(wave)"]
            ?? LoadProjectionService.lastWorkingLoad(for: exerciseId, currentSession: session, context: context, customExercises: custom)
        memo.last.updateValue(last, forKey: "\(seen)|\(wave)")
        let sized = opening(reps: item.targetReps, rir: item.targetRIR, role: .backOff)
        let sizedDate = sized.sets.map(\.date).max() ?? .distantPast
        // A load lifted for reps the slot does not ask for is not the slot's load: on a tie the sized one is used then.
        func inBand(_ last: (load: Double, session: Session)) -> Bool {
            guard let reps = reps(of: exerciseId, at: last.load, in: last.session) else { return true }
            let low = item.repMin ?? item.targetReps
            return (low...max(low, item.repMax ?? item.targetReps)).contains(reps)
        }
        let backOff: Double
        if let last, sized.load <= 0 || sizedDate < last.session.date || (sizedDate == last.session.date && inBand(last)) {
            backOff = last.load
        } else {
            backOff = sized.load
        }

        var top: Double?
        if item.hasTopSet {
            top = kept(opening(reps: item.topRepMin ?? item.targetReps, rir: item.topRIR ?? item.targetRIR, role: .top).load)
        }
        return Loads(backOff: kept(backOff), top: top)
    }

    /// The reps a session did the lift for: the middle of its back-off working sets, from the item the last working load came from.
    private static func reps(of exerciseId: String, at load: Double, in session: Session) -> Int? {
        let canonical = ExerciseCatalog.canonicalExerciseId(for: exerciseId)
        for item in session.items.sorted(by: { $0.order < $1.order })
        where ExerciseCatalog.canonicalExerciseId(for: item.exerciseId) == canonical {
            let rows = WorkingSetFilter.workingRows(of: item, role: .backOff)
            guard rows.last?.load == load else { continue }
            let reps = rows.map(\.reps).sorted()
            return reps[reps.count / 2]
        }
        return nil
    }
}
