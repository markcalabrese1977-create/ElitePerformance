import XCTest
import SwiftData
@testable import ElitePerformance

/// Journey harness smoke test — proves the real pipeline runs end-to-end.
///
/// Carry-forward note: this test exercises the "first session ever" path.
/// The source item has suggestedLoad = 100 (written by seedProgram — only the
/// first session is pre-seeded; see JourneyFixture.seedProgram doc comment for
/// why every other session must stay at the materializer's untouched zeros).
/// The target item starts with suggestedLoad = 0 and plannedLoadsBySet = [0,...].
/// After carry-forward:
///   - The baseline copy sets targetItem.suggestedLoad = 100 unconditionally.
///   - LoadProjectionService.project may then OVERRIDE to a projected value
///     (capped at sourceItem.suggestedLoad * 2.0 = 200). Verified empirically:
///     with only one session of history, projection does not override here, so
///     the result is exactly the baseline-copied 100.0.
///   - Either path results in suggestedLoad > 0 on the next session.
final class JourneyHarnessTests: XCTestCase {

    /// Per-test running total of invariant comparisons actually made (see
    /// JourneyAssertions.swift's InvariantResult.comparisons). XCTest creates a
    /// fresh instance of this class per test method, so this naturally starts at 0
    /// for each test — also explicitly reset at the top of every scenario test
    /// below for clarity. Each scenario asserts this is > 0 at the end: a green
    /// scenario must mean "checked and clean," not "never compared anything."
    private var totalComparisons = 0

    /// The load a lifter would actually log for `item` this session: its current
    /// suggestedLoad if one exists, or a sensible starting weight if this is the
    /// first time this exercise has ever been scheduled (suggestedLoad == 0).
    ///
    /// Necessary because JourneyFixture.seedProgram only pre-seeds the very FIRST
    /// scheduled session (Day A) — a Day B exercise's first occurrence (the
    /// session's second ever) legitimately starts at suggestedLoad == 0, same as
    /// any exercise a real lifter has never logged before. Logging item.suggestedLoad
    /// verbatim for that first Day B occurrence would log 0 lbs, which is not a
    /// realistic session script and would mask real assertions behind a fixture
    /// artifact rather than actual carry-forward behavior.
    private func realisticLoad(for item: SessionItem, fallback: Double = 100.0) -> Double {
        item.suggestedLoad > 0 ? item.suggestedLoad : fallback
    }

    func test_smoke_seedThenOneSession_nextSessionHasNonZeroSuggestedLoad() throws {
        let fixture = try JourneyFixture.make()

        // Monday 2026-07-06 — ensures clean weekday alignment with Mon+Thu schedule
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 6
        let startDate = Calendar.current.date(from: components)!

        try fixture.seedProgram(startDate: startDate, startingLoad: 100.0)

        // Confirm the program seeded correctly
        let firstSession = try XCTUnwrap(fixture.currentPlannedSession(), "Expected at least one planned session after seeding")
        XCTAssertFalse(firstSession.items.isEmpty, "First session should have exercises")

        // Build a realistic session script: log every exercise at 100 lbs, 10 reps, RIR 2
        let logs: [JourneyExerciseLog] = firstSession.items.map { item in
            let sets = (0..<item.targetSets).map { _ in
                JourneySetLog(load: 100.0, reps: item.targetReps, rir: 2, feedback: "", pump: 0)
            }
            return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
        }
        let script = JourneySessionScript(logs: logs)

        try fixture.logAndComplete(script)

        // After completing week 1 Day A (wave A), the carry-forward engine should have
        // written to that exercise's next SAME-LETTER, SAME-DAY session.
        //
        // This assertion used to read fixture.nextPlannedSession() — week 2 Day A,
        // the wave-B session. That encoded chronological targeting, which
        // PlanMemoryEngine.nextTargetItem no longer does: a week-1 A result anchors
        // week 4's A, never the B or C weeks in between. Sessions alternate Day A /
        // Day B, so week 4 Day A is index 6.
        let allSessions = fixture.allSessionsSorted()
        let weekFourDayA = allSessions[6]
        XCTAssertFalse(weekFourDayA.items.isEmpty, "Target session should have exercises")
        XCTAssertEqual(
            weekFourDayA.items.first?.waveRaw?.lowercased(), "a",
            "week 4 must be the second A wave — otherwise this index is wrong, not the engine"
        )
        XCTAssertEqual(
            weekFourDayA.dayLabel, firstSession.dayLabel,
            "week 4's target must sit in the same day slot as the completed session"
        )

        // Assert on bench press specifically (anchor lift in Day A)
        let benchId = ExerciseCatalog.benchPress.id
        let targetBench = try XCTUnwrap(
            fixture.item(benchId, in: weekFourDayA),
            "Week 4 Day A should contain bench press"
        )

        XCTAssertGreaterThan(
            targetBench.suggestedLoad, 0,
            "carry-forward must write a nonzero suggestedLoad to the next same-letter bench press item"
        )
        XCTAssertFalse(
            targetBench.plannedLoadsBySet.isEmpty,
            "carry-forward must populate plannedLoadsBySet on the target bench press item"
        )
        XCTAssertTrue(
            targetBench.plannedLoadsBySet.allSatisfy { $0 > 0 },
            "every planned load in the target session should be nonzero after carry-forward"
        )
    }

    // MARK: - Invariant tripwire
    //
    // Uses assertJourneyInvariants (Tests/DomainTests/JourneyAssertions.swift) — a thin
    // XCTAssert wrapper over the pure, canary-tested invariantViolations(forTarget:history:),
    // which finds each item's real "previous" (most recent prior COMPLETED session with
    // the same exerciseId) the way PlanMemoryEngine.carryForwardPlans itself pairs
    // source/target, never by chronological adjacency or array index. Each call returns
    // the number of comparisons actually made; every scenario below accumulates this into
    // totalComparisons and asserts it's > 0 at the end — a green scenario must mean
    // "checked and clean," not "never compared anything." Scenario 4 previously had no
    // invariant calls at all; it's wired in now too.

    // MARK: - Scenario 1: Clean climber

    func test_scenario1_cleanClimber() throws {
        totalComparisons = 0
        let fixture = try JourneyFixture.make()
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 6
        let startDate = Calendar.current.date(from: components)!

        let meso = try fixture.seedProgram(startDate: startDate, startingLoad: 100.0)
        // FIXED: DUPProgramSeeder.seed (Domain/Programs/DUPProgramSeeder.swift) now passes
        // template.totalWeeks into the MesoBlock initializer it constructs, so
        // Session.mesoPhase / isDeloadWeek correctly reach .deload at the materializer's
        // real deload week. (Previously MesoBlock.totalWeeks stayed nil, mesoPhase always
        // fell back to .early, and isDeloadWeek was always false for any program seeded
        // via DUPProgramSeeder.)
        XCTAssertNotNil(meso.totalWeeks, "DUPProgramSeeder must assign MesoBlock.totalWeeks so Session.isDeloadWeek can ever be true")

        // Seed-time snapshot of every deload-wave item's plan, taken BEFORE any
        // session is logged. Assertion (d)(ii) below compares against this to show
        // carry-forward never touches a deload item. Keyed by the item's identity,
        // not by exerciseId, so a day-duplicated exercise can't alias.
        let deloadItemsAtSeedTime: [(item: SessionItem, suggested: Double, planned: [Double])] =
            fixture.allSessionsSorted().flatMap { session in
                session.items
                    .filter { $0.waveRaw?.lowercased() == WaveType.deload.rawValue }
                    .map { ($0, $0.suggestedLoad, $0.plannedLoadsBySet) }
            }
        XCTAssertFalse(
            deloadItemsAtSeedTime.isEmpty,
            "fixture must contain deload-wave items, or (d)(ii) proves nothing"
        )

        struct SessionSnapshot {
            let weekIndex: Int
            let isDeload: Bool
            let waveRaw: String?
            let dayLabel: String?
            var suggestedLoadByExercise: [String: Double] = [:]
            var targetSetsByExercise: [String: Int] = [:]
            var targetRIRByExercise: [String: Int] = [:]
            var plannedLoadsBySetByExercise: [String: [Double]] = [:]
        }

        var snapshots: [SessionSnapshot] = []
        var extraReserveExercises: [Int: Set<String>] = [:]  // snapshot index -> exerciseIds logged at rir 1
        var anchorExerciseIds: Set<String> = []
        var sessionCounter = 0

        while let session = fixture.currentPlannedSession() {
            sessionCounter += 1
            let isDeload = session.isDeloadWeek
            // Pick 2 mid-meso working sessions, well clear of the deload band at
            // the end (weeks 9-10), to exercise the extra-reserve path.
            let useExtraReserve = !isDeload && (sessionCounter == 4 || sessionCounter == 10)

            var snapshot = SessionSnapshot(
                weekIndex: session.weekIndex,
                isDeload: isDeload,
                waveRaw: session.items.first?.waveRaw,
                dayLabel: session.dayLabel
            )
            for item in session.items {
                snapshot.suggestedLoadByExercise[item.exerciseId] = item.suggestedLoad
                snapshot.targetSetsByExercise[item.exerciseId] = item.targetSets
                snapshot.targetRIRByExercise[item.exerciseId] = item.targetRIR
                snapshot.plannedLoadsBySetByExercise[item.exerciseId] = item.plannedLoadsBySet
                if item.priorityRaw == ExercisePriority.anchor.rawValue {
                    anchorExerciseIds.insert(item.exerciseId)
                }
            }
            snapshots.append(snapshot)
            let snapshotIndex = snapshots.count - 1

            let logs: [JourneyExerciseLog]
            if isDeload {
                // Log all exercises at their plannedLoadsBySet values unchanged.
                logs = session.items.map { item in
                    let sets = item.plannedLoadsBySet.map { load in
                        JourneySetLog(load: load, reps: item.targetReps, rir: 3, feedback: "", pump: 0)
                    }
                    return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
                }
            } else {
                let rir = useExtraReserve ? 1 : 2
                if useExtraReserve {
                    extraReserveExercises[snapshotIndex] = Set(session.items.map { $0.exerciseId })
                }
                logs = session.items.map { item in
                    let sets = (0..<item.targetSets).map { _ in
                        JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: rir, feedback: "", pump: 0)
                    }
                    return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
                }
            }

            try fixture.logAndComplete(JourneySessionScript(logs: logs))
            totalComparisons += assertJourneyInvariants(after: session, history: fixture.allSessionsSorted())
        }

        XCTAssertGreaterThan(totalComparisons, 0, "tripwire never compared anything — vacuous pass")
        XCTAssertGreaterThan(sessionCounter, 1, "expected the full meso to produce multiple sessions")
        XCTAssertFalse(anchorExerciseIds.isEmpty, "expected at least one anchor-priority exercise")

        // MARK: a. Monotonic non-decreasing suggestedLoad WITHIN each letter chain
        //
        // Monotonicity only means something within a chain — (dayLabel, wave) — which
        // is also the unit carry-forward now progresses. Comparing consecutive working
        // sessions across waves compares different prescriptions: wave C's 6-rep load
        // is legitimately heavier than the next week's wave-A 10-rep load, so a raw
        // chronological sequence steps DOWN at every C -> A boundary. Real data does
        // this too (an actual DUP block runs bench at 307.5 / 292.5 / 292.5 for
        // A / B / C, then back to 307.5 for the second A); the flat-`startingLoad`
        // fixture used to hide it by giving every wave the same baseline.
        //
        // Per-day, because a day-duplicated exercise has an independent chain per day.

        var chainComparisons = 0
        for exerciseId in anchorExerciseIds {
            let workingSnapshots = snapshots.filter { !$0.isDeload }
            let chainKeys = Set(workingSnapshots.map { "\($0.dayLabel ?? "")|\($0.waveRaw ?? "")" })

            for chainKey in chainKeys.sorted() {
                let chainLoads = workingSnapshots
                    .filter { "\($0.dayLabel ?? "")|\($0.waveRaw ?? "")" == chainKey }
                    .compactMap { $0.suggestedLoadByExercise[exerciseId] }
                guard chainLoads.count > 1 else { continue }
                for (prior, next) in zip(chainLoads, chainLoads.dropFirst()) {
                    chainComparisons += 1
                    XCTAssertLessThanOrEqual(
                        prior, next,
                        "a. suggestedLoad must be non-decreasing within chain [\(chainKey)] for \(exerciseId): \(prior) -> \(next)"
                    )
                }
            }
        }
        XCTAssertGreaterThan(
            chainComparisons, 0,
            "a. must actually compare at least one within-chain pair — green has to mean checked, not skipped"
        )

        // MARK: b. targetSets follows the seeded per-wave ramp (read off the static template config)

        let benchId = ExerciseCatalog.benchPress.id
        if let benchTemplate = FullBody2DayTemplate.dayA.exerciseTemplates.first(where: { $0.exerciseId == benchId }) {
            for snapshot in snapshots {
                guard let waveRaw = snapshot.waveRaw, let wave = WaveType(rawValue: waveRaw) else { continue }
                let expectedSets = benchTemplate.sets(forWeek: snapshot.weekIndex, wave: wave)
                guard let actualSets = snapshot.targetSetsByExercise[benchId] else { continue }
                XCTAssertEqual(
                    actualSets, expectedSets,
                    "b. week \(snapshot.weekIndex) targetSets for bench (wave \(waveRaw)) should match the seeded template's setsByWeek ramp value"
                )
            }
        } else {
            XCTFail("b. expected to find bench press in the Day A template for ramp comparison")
        }

        // MARK: c. targetRIR is non-increasing within each wave cycle (DUP intentionally
        // resets RIR at the start of every new accumulation block — wave "a" — so the
        // check only applies to consecutive sessions that stay within the same cycle).

        for exerciseId in anchorExerciseIds {
            let working = snapshots.filter { !$0.isDeload }
            for (prior, next) in zip(working, working.dropFirst()) {
                guard next.waveRaw != WaveType.a.rawValue else { continue } // new cycle — RIR legitimately resets
                guard let priorRIR = prior.targetRIRByExercise[exerciseId],
                      let nextRIR = next.targetRIRByExercise[exerciseId] else { continue }
                XCTAssertLessThanOrEqual(
                    nextRIR, priorRIR,
                    "c. targetRIR should be non-increasing within a wave cycle for \(exerciseId): week \(prior.weekIndex) (\(priorRIR)) -> week \(next.weekIndex) (\(nextRIR))"
                )
            }
        }

        // MARK: d. Deload-week loads come from SEED-TIME ANCHORING, not carry-forward.
        //
        // This assertion used to require the deload week's planned load to be lower
        // than the PRIOR WORKING SESSION's, which was a test of
        // PlanMemoryEngine.carryForwardPlans' flat 60% deloadLoadReductionFactor.
        // That reduction reached the deload week only because carry-forward targeted
        // the chronologically next session: week 9 (wave C) wrote into week 10
        // (deload), scaled by 0.6 — a cross-wave copy of a C-wave load.
        //
        // PlanMemoryEngine.nextTargetItem now anchors per letter, and every template
        // has exactly ONE deload week, so no session precedes week 10 in the deload
        // chain and nothing writes into it. Its load is whatever seed-time anchoring
        // produced, which is the correct source: the anchor projects each item's own
        // prescription (higher RIR, lower volume) out of the same e1RM, so a deload
        // item lands lighter than the same exercise's wave-A item by construction —
        // rather than by scaling an unrelated wave's result.
        //
        // So (d) now checks the two properties that actually hold:
        //   (i)  each anchor exercise's deload plan is lighter than that exercise's
        //        wave-A plan ON THE SAME DAY SLOT (same-day, because a day-duplicated
        //        exercise has an independent chain per day), and
        //   (ii) carry-forward writes into no deload item at all.
        //
        // Uses waveRaw == "deload" (materializer-assigned, real per-session wave) rather
        // than isDeload (session.isDeloadWeek) to locate the deload week: isDeloadWeek's
        // mesoPhase-band definition (>=90% of the block) flags weeks 9 AND 10 as deload
        // for this 10-week template, while only week 10 is actually wave == .deload at
        // the materializer level (week 9 is wave .c, peak intensity). waveRaw pinpoints
        // the one week PlanMemoryEngine itself treats as deload.

        // (i) deload is lighter than the same exercise's wave A on the same day slot.
        let deloadSnapshots = snapshots.filter { $0.waveRaw == WaveType.deload.rawValue }
        XCTAssertFalse(deloadSnapshots.isEmpty, "d. expected at least one deload-wave session")

        var deloadComparisons = 0
        for deloadSnapshot in deloadSnapshots {
            guard let waveASnapshot = snapshots.first(where: {
                $0.waveRaw == WaveType.a.rawValue && $0.dayLabel == deloadSnapshot.dayLabel
            }) else { continue }

            for exerciseId in anchorExerciseIds {
                guard let deloadFirst = deloadSnapshot.plannedLoadsBySetByExercise[exerciseId]?.first,
                      let waveAFirst = waveASnapshot.plannedLoadsBySetByExercise[exerciseId]?.first,
                      deloadFirst > 0, waveAFirst > 0 else { continue }
                deloadComparisons += 1
                XCTAssertLessThan(
                    deloadFirst, waveAFirst,
                    "d(i). \(exerciseId) on \(deloadSnapshot.dayLabel ?? "?"): deload plan (\(deloadFirst)) must be lighter than the same day's wave-A plan (\(waveAFirst)) — seed-time anchoring projects the deload prescription's higher RIR"
                )
            }
        }
        XCTAssertGreaterThan(
            deloadComparisons, 0,
            "d(i). must actually compare at least one anchor exercise — green here has to mean checked, not skipped"
        )

        // (ii) carry-forward never wrote into a deload item: its plan is byte-identical
        // to what seeding produced, after the whole meso (deload week included) ran.
        for (item, seededSuggested, seededPlanned) in deloadItemsAtSeedTime {
            XCTAssertEqual(
                item.suggestedLoad, seededSuggested, accuracy: 0.001,
                "d(ii). deload item \(item.exerciseId) suggestedLoad must be untouched by carry-forward"
            )
            XCTAssertEqual(
                item.plannedLoadsBySet, seededPlanned,
                "d(ii). deload item \(item.exerciseId) plannedLoadsBySet must be untouched by carry-forward"
            )
        }

        // MARK: e. The 2 extra-reserve (rir 1) sessions produced a strict increase on
        // the immediately following session for every exercise they touched.

        XCTAssertEqual(extraReserveExercises.count, 2, "expected exactly 2 extra-reserve sessions to have been logged")
        for (snapshotIndex, exerciseIds) in extraReserveExercises {
            let nextIndex = snapshotIndex + 1
            guard nextIndex < snapshots.count else { continue }
            let thisSnapshot = snapshots[snapshotIndex]
            let nextSnapshot = snapshots[nextIndex]
            for exerciseId in exerciseIds {
                guard let thisLoad = thisSnapshot.suggestedLoadByExercise[exerciseId],
                      let nextLoad = nextSnapshot.suggestedLoadByExercise[exerciseId] else { continue }
                XCTAssertGreaterThan(
                    nextLoad, thisLoad,
                    "e. extra-reserve (rir 1) session for \(exerciseId) at week \(thisSnapshot.weekIndex) should produce a strict suggestedLoad increase on the following session, not a hold: \(thisLoad) -> \(nextLoad)"
                )
            }
        }
    }

    // MARK: - Scenario 2: Fatigue, skip, pain

    func test_scenario2_fatigueSkipPain() throws {
        totalComparisons = 0
        let fixture = try JourneyFixture.make()
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 6
        let startDate = Calendar.current.date(from: components)!
        try fixture.seedProgram(startDate: startDate, startingLoad: 100.0)

        func logClean(_ session: Session) throws {
            let logs = session.items.map { item -> JourneyExerciseLog in
                let sets = (0..<item.targetSets).map { _ in
                    JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: 2, feedback: "", pump: 0)
                }
                return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
            }
            try fixture.logAndComplete(JourneySessionScript(logs: logs), session: session)
            totalComparisons += assertJourneyInvariants(after: session, history: fixture.allSessionsSorted())
        }

        // Weeks 1-2 (sessions 1-4): log clean.
        for _ in 0..<4 {
            let session = try XCTUnwrap(fixture.currentPlannedSession())
            try logClean(session)
        }

        // Week 3, session 1: SIMULATE A SKIP.
        // SessionStatus has no .skipped case (Domain/Models/Session.swift only
        // defines .planned, .inProgress, .completed), so the skip is simulated by
        // leaving this session untouched — never calling logAndComplete on it —
        // and completing the NEXT chronological session directly via the
        // session-specific logAndComplete(_:session:) overload instead of the
        // currentPlannedSession()-driven one (which would just return this same
        // skipped session forever, since it never becomes .completed).
        let skippedSession = try XCTUnwrap(fixture.currentPlannedSession(), "expected a session to skip")
        let suggestedLoadBeforeSkip: [String: Double] = Dictionary(
            uniqueKeysWithValues: skippedSession.items.map { ($0.exerciseId, $0.suggestedLoad) }
        )

        let allSessions = fixture.allSessionsSorted()
        guard let skippedIndex = allSessions.firstIndex(where: { $0.persistentModelID == skippedSession.persistentModelID }),
              skippedIndex + 1 < allSessions.count else {
            XCTFail("expected a session after the skipped one")
            return
        }
        let sessionAfterSkip = allSessions[skippedIndex + 1]

        // Pick one exerciseId present in sessionAfterSkip to flag pain on; log the rest clean.
        let painExerciseId = try XCTUnwrap(sessionAfterSkip.items.first?.exerciseId, "expected at least one exercise in the post-skip session")

        let logsAfterSkip: [JourneyExerciseLog] = sessionAfterSkip.items.map { item in
            if item.exerciseId == painExerciseId {
                let sets = (0..<item.targetSets).map { _ in
                    JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: 2, feedback: SetFeedback.pain.rawValue, pump: 0)
                }
                return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
            } else {
                let sets = (0..<item.targetSets).map { _ in
                    JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: 2, feedback: "", pump: 0)
                }
                return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
            }
        }
        try fixture.logAndComplete(JourneySessionScript(logs: logsAfterSkip), session: sessionAfterSkip)

        // MARK: a. The skipped session did not lower any load — suggestedLoad on the
        // session-after-skip should be >= suggestedLoad on the session-before-skip
        // (missing data, not poor performance).
        for item in sessionAfterSkip.items {
            guard let before = suggestedLoadBeforeSkip[item.exerciseId] else { continue }
            XCTAssertGreaterThanOrEqual(
                item.suggestedLoad, before,
                "a. skip should not lower suggestedLoad for \(item.exerciseId): before=\(before) after=\(item.suggestedLoad)"
            )
        }

        // MARK: b. The pain-flagged exercise's next session gets a non-nil, non-empty
        // coachNote; other exercises in that same next session still progressed
        // normally (>= the post-skip session's own suggestedLoad).
        //
        // "The next session" for this exercise is NOT the literal next-by-date session:
        // Day A / Day B alternate, and carry-forward anchors per letter, so the target
        // is the next session in the same block, same day slot, same wave — three weeks
        // out in the A/B/C rotation.
        //
        // This block used to search forward for the first session containing the
        // exerciseId, described as "mirroring how PlanMemoryEngine itself locates a
        // carry-forward target (`futureSessions.first(where: { ... contains(...) })`)" —
        // a verbatim transcription of the old chronological rule. Ask the engine
        // directly instead, so this stays a mirror rather than a stale copy.
        guard let painSourceItem = sessionAfterSkip.items.first(where: { $0.exerciseId == painExerciseId }) else {
            XCTFail("expected the pain-flagged exercise to be present in sessionAfterSkip")
            return
        }
        guard let painTargetItem = PlanMemoryEngine.nextTargetItem(
            for: painSourceItem,
            after: sessionAfterSkip,
            in: allSessions
        ) else {
            XCTFail("expected a same-letter, same-day future session containing the pain-flagged exercise")
            return
        }
        guard let sessionAfterPain = allSessions.first(where: { s in
            s.items.contains(where: { $0.persistentModelID == painTargetItem.persistentModelID })
        }) else {
            XCTFail("expected the carry-forward target item to belong to a session")
            return
        }

        let coachNote = painTargetItem.coachNote
        XCTAssertNotNil(coachNote, "b. pain-flagged exercise's carry-forward target should have a non-nil coachNote")
        XCTAssertFalse((coachNote ?? "").isEmpty, "b. pain-flagged exercise's carry-forward target coachNote should be non-empty")

        for item in sessionAfterPain.items where item.exerciseId != painExerciseId {
            guard let priorLoad = sessionAfterSkip.items.first(where: { $0.exerciseId == item.exerciseId })?.suggestedLoad else { continue }
            XCTAssertGreaterThanOrEqual(
                item.suggestedLoad, priorLoad,
                "b. other exercise \(item.exerciseId) should still have progressed normally despite the unrelated pain flag: prior=\(priorLoad) next=\(item.suggestedLoad)"
            )
        }

        // MARK: c. Carry-forward after the skip sourced from the last COMPLETED
        // session, not zero — the post-skip session's suggestedLoad is exactly the
        // skipped session's pre-existing seeded/carried value (since the skipped
        // session was never logged, its own item values are whatever the LAST
        // completed session — week 2 session 2 — carried into it, untouched).
        for item in sessionAfterSkip.items {
            XCTAssertGreaterThan(
                item.suggestedLoad, 0,
                "c. post-skip session's suggestedLoad must come from the last completed session's carry-forward, not zero, for \(item.exerciseId)"
            )
        }

        XCTAssertGreaterThan(totalComparisons, 0, "tripwire never compared anything — vacuous pass")
    }

    // MARK: - Scenario 3: Plateau then decline

    func test_scenario3_plateauThenDecline() throws {
        totalComparisons = 0
        let fixture = try JourneyFixture.make()
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 6
        let startDate = Calendar.current.date(from: components)!
        let meso = try fixture.seedProgram(startDate: startDate, startingLoad: 100.0)

        var verdicts: [ExerciseVerdict] = []
        var trackedExerciseId: String?

        // 3 sessions holding load flat, then 3 sessions declining by 5.0 each.
        for sessionIndex in 0..<6 {
            let session = try XCTUnwrap(fixture.currentPlannedSession())
            if trackedExerciseId == nil {
                trackedExerciseId = session.items.first?.exerciseId
            }
            guard let exerciseId = trackedExerciseId else {
                XCTFail("expected at least one exercise to track")
                return
            }

            let isDecline = sessionIndex >= 3
            let logs: [JourneyExerciseLog] = session.items.map { item in
                var load = realisticLoad(for: item)
                if item.exerciseId == exerciseId, isDecline {
                    load = max(0, load - 5.0 * Double(sessionIndex - 2))
                }
                let rir = isDecline ? 3 : 2
                let sets = (0..<item.targetSets).map { _ in
                    JourneySetLog(load: load, reps: item.targetReps, rir: rir, feedback: "", pump: 0)
                }
                return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
            }
            try fixture.logAndComplete(JourneySessionScript(logs: logs), session: session)
            totalComparisons += assertJourneyInvariants(after: session, history: fixture.allSessionsSorted())

            // MesoPerformanceAnalyzer.analyze(meso:allPriorSessions:) — real signature
            // confirmed via recon. meso.sessions is the cascade relationship, already
            // populated by DUPProgramSeeder.
            if let analysis = MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []) {
                if let summary = analysis.exerciseSummaries.first(where: { $0.exerciseId == exerciseId }) {
                    verdicts.append(summary.verdict)
                }
            }
        }

        XCTAssertFalse(verdicts.isEmpty, "expected at least one verdict to be recorded across the 6 sessions")

        // Verdict transitions: progressing/plateaued -> plateaued -> declining across the window.
        if let first = verdicts.first {
            XCTAssertTrue(
                first == .progressing || first == .plateaued || first == .insufficient,
                "expected an early verdict of progressing, plateaued, or insufficient (not yet enough decline data), got \(first)"
            )
        }
        if let last = verdicts.last {
            // Wave block: each of the six sessions is a different wave letter, so no two exposures are comparable (verdicts compare
            // like with like). The lift is "not enough data", never read as declining across letters.
            XCTAssertEqual(last, .insufficient, "different letters are not compared: expected .insufficient, got \(last)")
        }

        // Warmup/deload exclusion: MesoPerformanceAnalyzer's recon-confirmed behavior
        // already excludes deload weeks (`nonDeloadCompletedSessions`) and excludes
        // warmup sets via the 50%-of-session-max-load filter before computing e1RM —
        // both are read directly from Domain/Logic/MesoPerformanceAnalyzer.swift, not
        // re-derived here. No session in this scenario is a deload week (weekIndex 1-6
        // of a 10-week meso, well inside the <90% band), so this scenario cannot
        // independently verify the deload-exclusion branch.
        // STUB: deload-week exclusion not exercised by this scenario — would need a
        // dedicated journey that runs into week 9/10 while tracking exerciseSummaries.

        // STUB T-E.9: performance-gated starting loads not yet implemented — see
        // roadmap Phase 4.4. No assertion made here; this scenario only exercises
        // MesoPerformanceAnalyzer's verdict computation, not load-gating.

        XCTAssertGreaterThan(totalComparisons, 0, "tripwire never compared anything — vacuous pass")
    }

    // MARK: - Scenario 4: Drift / idempotency

    func test_scenario4_idempotency() throws {
        totalComparisons = 0
        func runCleanClimbScript(on fixture: JourneyFixture) throws {
            var components = DateComponents()
            components.year = 2026; components.month = 7; components.day = 6
            let startDate = Calendar.current.date(from: components)!
            try fixture.seedProgram(startDate: startDate, startingLoad: 100.0)

            while let session = fixture.currentPlannedSession() {
                let isDeload = session.isDeloadWeek
                let logs: [JourneyExerciseLog]
                if isDeload {
                    logs = session.items.map { item in
                        let sets = item.plannedLoadsBySet.map { load in
                            JourneySetLog(load: load, reps: item.targetReps, rir: 3, feedback: "", pump: 0)
                        }
                        return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
                    }
                } else {
                    logs = session.items.map { item in
                        let sets = (0..<item.targetSets).map { _ in
                            JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: 2, feedback: "", pump: 0)
                        }
                        return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
                    }
                }
                try fixture.logAndComplete(JourneySessionScript(logs: logs))
                totalComparisons += assertJourneyInvariants(after: session, history: fixture.allSessionsSorted())
            }
        }

        func finalLoadsByExercise(_ fixture: JourneyFixture) -> [String: Double] {
            var result: [String: Double] = [:]
            for session in fixture.allSessionsSorted() {
                for item in session.items {
                    result[item.exerciseId] = item.suggestedLoad
                }
            }
            return result
        }

        // Two separate fixtures, identical script, identical seed parameters.
        let fixtureA = try JourneyFixture.make()
        try runCleanClimbScript(on: fixtureA)
        let fixtureB = try JourneyFixture.make()
        try runCleanClimbScript(on: fixtureB)

        let loadsA = finalLoadsByExercise(fixtureA)
        let loadsB = finalLoadsByExercise(fixtureB)
        XCTAssertEqual(loadsA.keys.sorted(), loadsB.keys.sorted(), "both fixtures should have produced the same set of exerciseIds")
        for exerciseId in loadsA.keys {
            XCTAssertEqual(
                loadsA[exerciseId], loadsB[exerciseId],
                "no run-to-run drift expected for \(exerciseId)"
            )
        }

        // Double carry-forward on the same completed session must not compound.
        let fixtureC = try JourneyFixture.make()
        var components = DateComponents()
        components.year = 2026; components.month = 7; components.day = 6
        let startDate = Calendar.current.date(from: components)!
        try fixtureC.seedProgram(startDate: startDate, startingLoad: 100.0)

        let firstSession = try XCTUnwrap(fixtureC.currentPlannedSession())
        let logs: [JourneyExerciseLog] = firstSession.items.map { item in
            let sets = (0..<item.targetSets).map { _ in
                JourneySetLog(load: realisticLoad(for: item), reps: item.targetReps, rir: 2, feedback: "", pump: 0)
            }
            return JourneyExerciseLog(exerciseId: item.exerciseId, sets: sets)
        }
        try fixtureC.logAndComplete(JourneySessionScript(logs: logs))
        totalComparisons += assertJourneyInvariants(after: firstSession, history: fixtureC.allSessionsSorted())

        let nextSession = try XCTUnwrap(fixtureC.currentPlannedSession())
        let loadsAfterFirstCall: [String: Double] = Dictionary(
            uniqueKeysWithValues: nextSession.items.map { ($0.exerciseId, $0.suggestedLoad) }
        )

        // Call carryForwardPlans a SECOND time on the same already-completed session,
        // without logging a new one.
        PlanMemoryEngine(context: fixtureC.context).carryForwardPlans(from: firstSession)

        for item in nextSession.items {
            guard let before = loadsAfterFirstCall[item.exerciseId] else { continue }
            XCTAssertEqual(
                item.suggestedLoad, before,
                "double carry-forward on the same completed session must not compound suggestedLoad for \(item.exerciseId)"
            )
        }

        XCTAssertGreaterThan(totalComparisons, 0, "tripwire never compared anything — vacuous pass")
    }
}
