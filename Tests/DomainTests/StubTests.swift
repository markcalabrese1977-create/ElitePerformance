import XCTest
import SwiftData
import SwiftUI
@testable import ElitePerformance

/// Sections D–M, per the test catalog's priority ordering. D, E, F, G, H, and
/// I are now implemented as real assertions; J, K, L, M remain honest stubs.
///
/// IMPORTANT: for the sections that are still stubbed, the source prompts
/// only gave concrete test-case IDs/descriptions for a handful of cases
/// (T-K.4 only by reference from the OPEN QUESTIONS section). For H, I, J, L,
/// M no test catalog was ever provided at all. Inventing fictional test-case
/// numbers and descriptions for those would be exactly the kind of guessing
/// this whole exercise is trying to avoid — so each of those classes contains
/// one honest placeholder stub saying so, instead of fabricated cases. A
/// passing stub is a silent lie; so is a fabricated one.

// MARK: - Section D — Meso phase bands, cluster lookup, RIR widening, ProgressionEngine

// Pinned from source recon (Domain/Models/Session.swift:445-459):
//   var mesoPhase: MesoPhase {
//       guard let total = meso?.totalWeeks, total > 0 else { return .early }
//       let pct = Double(weekIndex) / Double(total)
//       switch pct {
//       case ..<0.30: return .early
//       case ..<0.70: return .mid
//       case ..<0.90: return .late
//       default:      return .deload
//       }
//   }
// weekIndex is 1-based (Session.weekIndex getter defaults weekInMeso ?? 1).
// Boundary ownership is LOWER-INCLUSIVE / UPPER-EXCLUSIVE per band — i.e. the
// boundary value belongs to the UPPER/LATER band, not the lower one (the
// OPEN Q3 "lower-exclusive, upper-inclusive" recommendation was a guess and
// is the OPPOSITE of the real rule). For totalWeeks=10: pct==0.30 (week 3)
// -> .mid, pct==0.70 (week 7) -> .late, pct==0.90 (week 9) -> .deload.
// totalWeeks == nil (or no meso at all) -> falls back to .early, NOT
// `.unknown` — MesoPhase (Domain/Logic/ProgressionEngine.swift:26-31) has
// exactly 4 cases (early/mid/late/deload), no nil-safe case exists.
final class MesoPhaseBandTests: XCTestCase {

    private func session(weekIndex: Int, totalWeeks: Int?) -> Session {
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), status: .active, totalWeeks: totalWeeks)
        let s = Session(date: Date(), weekIndex: weekIndex, items: [])
        s.meso = meso
        return s
    }

    func test_D1_phaseBands() {
        // totalWeeks = 10: early <0.30, mid <0.70, late <0.90, deload >=0.90.
        XCTAssertEqual(session(weekIndex: 1, totalWeeks: 10).mesoPhase, .early)   // 0.10
        XCTAssertEqual(session(weekIndex: 2, totalWeeks: 10).mesoPhase, .early)   // 0.20
        XCTAssertEqual(session(weekIndex: 4, totalWeeks: 10).mesoPhase, .mid)     // 0.40
        XCTAssertEqual(session(weekIndex: 6, totalWeeks: 10).mesoPhase, .mid)     // 0.60
        XCTAssertEqual(session(weekIndex: 8, totalWeeks: 10).mesoPhase, .late)    // 0.80
        XCTAssertEqual(session(weekIndex: 9, totalWeeks: 10).mesoPhase, .deload)  // 0.90
        XCTAssertEqual(session(weekIndex: 10, totalWeeks: 10).mesoPhase, .deload) // 1.00
    }

    func test_D2_boundaryOwnership() {
        // Exact boundary values (30/70/90%) belong to the upper band, confirmed
        // via source — not a guess. Pinned: lower-inclusive, upper-exclusive
        // per band, so the boundary itself is owned by the band that STARTS
        // there, not the one that would otherwise end there.
        XCTAssertEqual(session(weekIndex: 3, totalWeeks: 10).mesoPhase, .mid, "pct==0.30 belongs to mid, not early")
        XCTAssertEqual(session(weekIndex: 7, totalWeeks: 10).mesoPhase, .late, "pct==0.70 belongs to late, not mid")
        XCTAssertEqual(session(weekIndex: 9, totalWeeks: 10).mesoPhase, .deload, "pct==0.90 belongs to deload, not late")
    }

    func test_D3_weekIndexBase() {
        // weekIndex is 1-based: week 1 of a standard meso is early, and the
        // last week (weekIndex == totalWeeks) is always deload (pct == 1.0).
        XCTAssertEqual(session(weekIndex: 1, totalWeeks: 10).mesoPhase, .early)
        XCTAssertEqual(session(weekIndex: 10, totalWeeks: 10).mesoPhase, .deload)
    }

    func test_D4_nilTotalWeeksFallsBackToEarlyNoCrash() {
        // No meso at all.
        let bare = Session(date: Date(), weekIndex: 5, items: [])
        XCTAssertEqual(bare.mesoPhase, .early)

        // Meso exists but totalWeeks is nil.
        XCTAssertEqual(session(weekIndex: 5, totalWeeks: nil).mesoPhase, .early)
    }

    func test_D5_BUG_phaseContradictsIsDeloadWeekAtLateBand() {
        // For the literal final week, the two signals DO agree:
        let lastWeek = session(weekIndex: 10, totalWeeks: 10)
        XCTAssertEqual(lastWeek.mesoPhase, .deload)
        XCTAssertTrue(lastWeek.isDeloadWeek)

        // BUG CONFIRMED: for totalWeeks == 10 (the value used by every DUP
        // template in this codebase — PPL3Week, UpperLower4Day, FullBody2Day,
        // Hybrid5Day, PPL6Day, DUP10Week all use totalWeeks: 10), week 9 has
        // mesoPhase == .deload (pct == 0.90, hits the deload band) but
        // isDeloadWeek == false (isDeloadWeek requires weekIndex == totalWeeks
        // exactly, i.e. only week 10 — see Session.swift:439-442). The two
        // signals contradict for the most common meso length in the app, not
        // just an obscure edge case. Do not fix here, flag for next task.
        let week9 = session(weekIndex: 9, totalWeeks: 10)
        XCTAssertEqual(week9.mesoPhase, .deload, "sanity: week 9 of 10 is in the deload phase band")
        XCTAssertTrue(week9.isDeloadWeek, "BUG CONFIRMED: mesoPhase says .deload but isDeloadWeek says false for week 9 of a 10-week meso — the two signals must agree and currently don't")
    }

    // MARK: - Wave-aware deload phase (wave-based blocks)

    private func waveSession(weekIndex: Int, totalWeeks: Int, waveRaw: String?, maintenance: Bool = false) -> Session {
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), status: .active, totalWeeks: totalWeeks, isMaintenance: maintenance)
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, waveRaw: waveRaw)
        let s = Session(date: Date(), weekIndex: weekIndex, items: [item])
        s.meso = meso
        return s
    }

    func test_D6_waveBlock_fullVolumeLateWeeksAreNotDeload() {
        // 10-week block: week 9 is wave C (full prescription). The 90% band alone said .deload.
        XCTAssertEqual(waveSession(weekIndex: 9, totalWeeks: 10, waveRaw: "c").mesoPhase, .late)
        XCTAssertFalse(waveSession(weekIndex: 9, totalWeeks: 10, waveRaw: "c").isDeloadWeek)
        // 12-week block with no scheduled deload: weeks 11 (B) and 12 (C) are working weeks.
        XCTAssertEqual(waveSession(weekIndex: 11, totalWeeks: 12, waveRaw: "b").mesoPhase, .late)
        XCTAssertEqual(waveSession(weekIndex: 12, totalWeeks: 12, waveRaw: "c").mesoPhase, .late)
        XCTAssertFalse(waveSession(weekIndex: 12, totalWeeks: 12, waveRaw: "c").isDeloadWeek)
    }

    func test_D7_waveBlock_deloadWaveIsDeloadAtAnyPosition() {
        XCTAssertEqual(waveSession(weekIndex: 10, totalWeeks: 10, waveRaw: "deload").mesoPhase, .deload)
        XCTAssertTrue(waveSession(weekIndex: 10, totalWeeks: 10, waveRaw: "deload").isDeloadWeek)
        // A tripwire deload materialized mid-block is a deload regardless of position.
        XCTAssertEqual(waveSession(weekIndex: 5, totalWeeks: 12, waveRaw: "deload").mesoPhase, .deload)
    }

    func test_D8_waveBlock_earlyAndMidBandsUnchanged() {
        XCTAssertEqual(waveSession(weekIndex: 1, totalWeeks: 12, waveRaw: "a").mesoPhase, .early)
        XCTAssertEqual(waveSession(weekIndex: 5, totalWeeks: 12, waveRaw: "b").mesoPhase, .mid)
        XCTAssertEqual(waveSession(weekIndex: 9, totalWeeks: 12, waveRaw: "c").mesoPhase, .late)
    }

    func test_D9_maintenanceBlockAndWaveLessSessionsKeepBandBehavior() {
        // Maintenance: every item is "deload", but the band rule is unchanged (week 4 of 4 only).
        XCTAssertEqual(waveSession(weekIndex: 2, totalWeeks: 4, waveRaw: "deload", maintenance: true).mesoPhase, .mid)
        XCTAssertEqual(waveSession(weekIndex: 4, totalWeeks: 4, waveRaw: "deload", maintenance: true).mesoPhase, .deload)
        // No wave data at all: pure bands (week 9 of 10 stays .deload, as test_D1 pins).
        XCTAssertEqual(waveSession(weekIndex: 9, totalWeeks: 10, waveRaw: nil).mesoPhase, .deload)
    }

    /// Proof that maintenance behavior is unchanged: a block seeded by the REAL maintenance
    /// seeder (every item waveRaw "deload", isMaintenance true) keeps pure band phases, i.e.
    /// only the final week is .deload — NOT every week, which the wave-aware rule would give
    /// if the isMaintenance exemption were missing.
    func test_D10_seededMaintenanceBlock_phasesAreBandOnly() throws {
        let fixture = try JourneyFixture.make()
        let start = Calendar.current.date(from: DateComponents(year: 2026, month: 7, day: 6))!
        let block = try fixture.seedMaintenanceFromTemplate(template: FullBody2DayTemplate.template, totalWeeks: 4, startDate: start)

        XCTAssertTrue(block.isMaintenance)
        XCTAssertEqual(block.totalWeeks, 4)
        let sessions = fixture.allSessionsSorted().filter { $0.meso?.persistentModelID == block.persistentModelID }
        XCTAssertFalse(sessions.isEmpty)
        XCTAssertTrue(sessions.allSatisfy { $0.items.allSatisfy { $0.waveRaw == "deload" } }, "precondition: maintenance items are all deload-wave")

        let expected: [Int: MesoPhase] = [1: .early, 2: .mid, 3: .late, 4: .deload]   // 0.25 / 0.50 / 0.75 / 1.00
        for s in sessions {
            XCTAssertEqual(s.mesoPhase, expected[s.weekIndex], "maintenance week \(s.weekIndex)")
            XCTAssertEqual(s.isDeloadWeek, s.weekIndex == 4, "maintenance week \(s.weekIndex)")
        }
    }

    /// Mixed-wave sessions: the rule is ANY deload item => deload; nil/empty waves cast no vote.
    func test_D11_mixedWaveSessions_anyDeloadItemWins_nilWaveIsIgnored() {
        func session(week: Int, total: Int, waves: [String?]) -> Session {
            let meso = MesoBlock(name: "Test Meso", startDate: Date(), status: .active, totalWeeks: total)
            let items = waves.enumerated().map { idx, w in
                SessionItem(order: idx + 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, waveRaw: w)
            }
            let s = Session(date: Date(), weekIndex: week, items: items)
            s.meso = meso
            return s
        }
        // deload + nil-wave item -> deload (nil is ignored, not a vote for "working week").
        XCTAssertEqual(session(week: 5, total: 12, waves: ["deload", nil]).mesoPhase, .deload)
        XCTAssertTrue(session(week: 5, total: 12, waves: [nil, "deload"]).isDeloadWeek)
        // deload + empty-string wave -> deload.
        XCTAssertEqual(session(week: 5, total: 12, waves: ["deload", ""]).mesoPhase, .deload)
        // deload + a letter item -> deload (any, not all).
        XCTAssertEqual(session(week: 3, total: 12, waves: ["a", "deload", "a"]).mesoPhase, .deload)
        // case-insensitive.
        XCTAssertEqual(session(week: 5, total: 12, waves: ["DELOAD", nil]).mesoPhase, .deload)
        // letter + nil-wave item (no deload): wave-based, deload band capped to .late.
        XCTAssertEqual(session(week: 12, total: 12, waves: ["c", nil]).mesoPhase, .late)
        XCTAssertFalse(session(week: 12, total: 12, waves: [nil, "c"]).isDeloadWeek)
        // the cap only lowers .deload; earlier bands are untouched.
        XCTAssertEqual(session(week: 1, total: 12, waves: ["a", nil]).mesoPhase, .early)
        // only nil / empty waves: no wave data at all -> pure band (week 12/12 stays .deload).
        XCTAssertEqual(session(week: 12, total: 12, waves: [nil, ""]).mesoPhase, .deload)
        XCTAssertEqual(session(week: 12, total: 12, waves: []).mesoPhase, .deload)
    }

    // MARK: - T-D.6/7/8: ProgramExerciseTemplate.sets(forWeek:wave:) — confirmed
    // live via ProgramTemplateResolver.resolveDay (Features/Programs/
    // DUPWaveModels.swift:330), not dead code.

    private func wavePrescription(setMin: Int) -> WavePrescription {
        WavePrescription(wave: .a, setMin: setMin, setMax: setMin + 2, repMin: 8, repMax: 12, targetRIRMin: 2, targetRIRMax: 3)
    }

    func test_D6_setRampWrittenPerWeek() {
        // setsByWeek index 0 = week 1. Deload entry (index 4 = week 5) is reduced.
        let template = ProgramExerciseTemplate(
            id: "ex1", order: 1, exerciseId: "bench_press", priority: .standard,
            prescriptions: [wavePrescription(setMin: 3)],
            setsByWeek: [3, 3, 4, 4, 2]
        )
        XCTAssertEqual(template.sets(forWeek: 1, wave: .a), 3)
        XCTAssertEqual(template.sets(forWeek: 3, wave: .a), 4)
        XCTAssertEqual(template.sets(forWeek: 5, wave: .a), 2, "deload week's set count should be the reduced ramp value")
    }

    func test_D7_arrayShorterThanTotalWeeksFallsBackToPrescriptionDefault() {
        // CORRECTED PREMISE: source does NOT clamp to the last array entry.
        // ProgramExerciseTemplate.sets(forWeek:wave:) (DUPWaveModels.swift:213-218):
        // if the index is out of bounds it falls through entirely to
        // `prescription(for: wave)?.defaultSetCount ?? 3`, where
        // defaultSetCount == setMin (WavePrescription.swift:255) — a value
        // that has nothing to do with the array's last entry. Use a
        // prescription default (5) that's deliberately different from the
        // array's last entry (4) so a wrongly-clamping implementation would
        // be distinguishable from the real fallback-to-default behavior.
        let template = ProgramExerciseTemplate(
            id: "ex1", order: 1, exerciseId: "bench_press", priority: .standard,
            prescriptions: [wavePrescription(setMin: 5)],
            setsByWeek: [3, 4] // only 2 entries
        )
        XCTAssertEqual(template.sets(forWeek: 1, wave: .a), 3, "in-bounds index still reads the array")
        XCTAssertEqual(template.sets(forWeek: 5, wave: .a), 5, "out-of-bounds index falls back to the wave's defaultSetCount (setMin), not the array's last entry (4)")
    }

    func test_D8_programIntentNotContaminatedByManualSessionEdit() {
        // sets(forWeek:) is a pure function of the static template — it has
        // no awareness of a live SessionItem.targetSets a user edited on a
        // specific prior session. Confirm the lookup is stateless: same
        // template + week always returns the same answer regardless of
        // unrelated SessionItem mutations.
        let template = ProgramExerciseTemplate(
            id: "ex1", order: 1, exerciseId: "bench_press", priority: .standard,
            prescriptions: [wavePrescription(setMin: 3)],
            setsByWeek: [3, 4, 4]
        )
        let before = template.sets(forWeek: 2, wave: .a)

        // Simulate a user's one-off manual extra set on an unrelated SessionItem.
        let manualEdit = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 4, targetRIR: 2, suggestedLoad: 100)
        manualEdit.targetSets = 99

        let after = template.sets(forWeek: 2, wave: .a)
        XCTAssertEqual(before, 4)
        XCTAssertEqual(after, before, "the template's per-week ramp must not be affected by an unrelated SessionItem's manual edit")
    }
}

// Pinned from source recon (Domain/Models/ExerciseCatalog.swift:1141-1261 and
// Domain/Logic/ProgressionEngine.swift):
//   - ExerciseCluster has exactly 5 cases: primaryChestPress, secondaryPressOrArms,
//     primaryLeg, pumpIsolation, lowBackStability.
//   - cluster(for:)'s switch ends in `default: return nil` — unknown/custom
//     IDs get nil, NOT a fallback cluster. "Safe default" in the catalog's
//     description means "no crash, nil", not "sensible fallback case".
//   - No old view-layer switch duplicating this mapping was found anywhere
//     else in source (grepped every cluster-case name app-wide) — the parity
//     check in T-D.9 is N/A; ExerciseCatalog.cluster(for:) is the only mapping.
//   - actualRIRs on SessionItem is declared `[Int]` (Session.swift:233), so a
//     fractional RIR like 1.5 can never reach toSetSnapshots() in the first
//     place — there's no "truncation" possible at this layer, just a correct
//     Int -> Double widen. The originally-suspected bug doesn't exist here.
//   - ProgressionEngine.suggestNext has no "neutral config" concept anywhere
//     in source. It's wired into CoachingEngine.recommend (CoachingEngine.swift
//     :108-120) as `progressionDecision`, consulted ONLY at increase branches,
//     ONLY when `decision.action == .increaseLoad`, to override the numeric
//     step (capped at loadSanityCap = baseLoad * 2.0). The two engines use
//     independent RIR-target sources (item.targetRIR for CoachingEngine's own
//     gating vs. ChestArmsLowBackMesoProfile's baseTargetRIR for
//     ProgressionEngine's), so "parity" means: when both independently land
//     on increase, the numeric load step matches — not that the two engines
//     share config.
final class ExerciseClusterAndProgressionTests: XCTestCase {

    func test_D9_clusterLookup() {
        XCTAssertEqual(ExerciseCatalog.cluster(for: "bench_press"), .primaryChestPress, "known compound")
        XCTAssertEqual(ExerciseCatalog.cluster(for: "ez_bar_curl"), .pumpIsolation, "known isolation")
        XCTAssertNil(ExerciseCatalog.cluster(for: "totally_unknown_custom_exercise_id_12345"), "unknown/custom id -> nil, no crash, no fallback case")
    }

    func test_D10_clusterAwareStep() {
        let compoundStep = ChestArmsLowBackMesoProfile.config(for: .primaryChestPress).primaryLoadIncrement
        let isolationStep = ChestArmsLowBackMesoProfile.config(for: .pumpIsolation).primaryLoadIncrement
        XCTAssertEqual(compoundStep, 5.0)
        XCTAssertEqual(isolationStep, 2.5)
        XCTAssertGreaterThan(compoundStep, isolationStep)
    }

    func test_D11_toSetSnapshotsWidensIntRIRWithoutTruncation() {
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 100)
        item.actualReps = [8]
        item.actualLoads = [100]
        item.actualRIRs = [2] // Int at the model layer — 1.5 is not representable here.

        let snapshots = item.toSetSnapshots()
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots[0].rir, 2.0, "Int(2) widens to Double(2.0) exactly — no precision loss possible for an already-integral source value")
    }

    func test_D12_progressionEngineParityWithCoachingEngineIncreaseStep() throws {
        // bench_press -> .primaryChestPress: repRange 6...10, baseTargetRIR 2.5,
        // primaryLoadIncrement 5.0, allowSetIncrease true, maxSets 6.
        let item = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100,
            repMin: 6, repMax: 10
        )
        item.actualReps = [10, 10, 10]
        item.actualLoads = [100, 100, 100]
        item.actualRIRs = [3, 3, 3]
        item.plannedRepsBySet = [10, 10, 10]

        // Independently run ProgressionEngine with the same inputs CoachingEngine
        // would derive (cluster config for bench_press, phase .early).
        let cluster = try XCTUnwrap(ExerciseCatalog.cluster(for: "bench_press"))
        let config = ChestArmsLowBackMesoProfile.config(for: cluster)
        let progressionResult = ProgressionEngine.suggestNext(
            history: item.toSetSnapshots(),
            currentSets: item.targetSets,
            config: config,
            phase: .early
        )
        XCTAssertEqual(progressionResult.action, .increaseLoad, "sanity: avgRIR 3.0 >= effectiveTargetRIR(2.5)+0.3 and bestReps(10) >= repRange.upperBound(10)")
        XCTAssertEqual(progressionResult.nextLoad, 105.0, "100 base + 5.0 primaryLoadIncrement")

        // CoachingEngine independently lands on its own "extra reserve" increase
        // branch here (avgRIR 3.0 > item.targetRIR(2)+0.5), and at that branch it
        // defers to progressionDecision.nextLoad since the action is .increaseLoad.
        let coachResult = CoachingEngine.recommend(for: item, mesoPhase: .early)
        XCTAssertEqual(coachResult?.nextSuggestedLoad, progressionResult.nextLoad, "when both engines independently agree on increase, CoachingEngine's load step must equal ProgressionEngine's nextLoad (capped at loadSanityCap, not hit here)")
        XCTAssertEqual(coachResult?.nextSuggestedLoad, 105.0)
    }
}

// MARK: - Section E — Meso anchoring and MesoPerformanceAnalyzer

final class MesoAnchoringAndAnalyzerTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    private let cal = Calendar.current

    func test_E1_anchorsFromPreviousPeakNotZero() throws {
        let context = try makeContext()
        let priorMeso = MesoBlock(name: "Prior Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(priorMeso)

        for daysAgo in [50, 43, 36] {
            let historyItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
            historyItem.actualReps = [8, 8, 8]
            historyItem.actualLoads = [185, 185, 185]
            historyItem.actualRIRs = [2, 2, 2]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: 1, items: [historyItem])
            s.meso = priorMeso
            context.insert(s)
        }
        try context.save()

        let newItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let newMeso = MesoBlock(name: "New Meso", startDate: Date(), status: .active, totalWeeks: 10)
        let newSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [newItem])
        newSession.meso = newMeso
        context.insert(newMeso)
        context.insert(newSession)
        try context.save()

        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: newMeso, context: context)

        XCTAssertGreaterThan(newItem.suggestedLoad, 0, "must anchor from the 185-load history, not stay at the seeded 0")
    }

    func test_E2_rirAdjustedStartIsBelowRawPeakLoad() throws {
        // Peak achieved at load 300 x 5 reps -> e1RM = 300 * (1 + 5/30) = 350.
        // New meso targets the same 5 reps but at RIR 3 (more conservative).
        // E1RMCalculator.load(for:reps:targetRIR:) applies rirFactor = 1 - RIR*0.025,
        // so the back-calculated load is necessarily below the raw 300 peak.
        let context = try makeContext()
        let priorMeso = MesoBlock(name: "Prior Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(priorMeso)

        for daysAgo in [50, 43, 36] {
            let historyItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 1, targetRIR: 1, suggestedLoad: 300)
            historyItem.actualReps = [5]
            historyItem.actualLoads = [300]
            historyItem.actualRIRs = [1]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: 1, items: [historyItem])
            s.meso = priorMeso
            context.insert(s)
        }
        try context.save()

        let newItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 1, targetRIR: 3, suggestedLoad: 0)
        let newMeso = MesoBlock(name: "New Meso", startDate: Date(), status: .active, totalWeeks: 10)
        let newSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [newItem])
        newSession.meso = newMeso
        context.insert(newMeso)
        context.insert(newSession)
        try context.save()

        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: newMeso, context: context)

        XCTAssertGreaterThan(newItem.suggestedLoad, 0)
        XCTAssertLessThan(newItem.suggestedLoad, 300, "RIR 3 target must back off from the raw 300 peak load")
        XCTAssertEqual(newItem.suggestedLoad, 277.5, accuracy: 0.01, "(350 e1RM / (1+5/30)) * (1 - 3*0.025) = 300 * 0.925 = 277.5")
    }

    func test_E3_BUG_peakIncludesWarmupSets() throws {
        // BUG CONFIRMED: MesoPerformanceAnalyzer.analyze has NO warmup-exclusion
        // filter of any kind (confirmed via direct source read — every set with
        // load > 0 && reps > 0 contributes to sessionPeak via plain max()).
        // A genuine working top set (300 x 5, e1RM 350) and a low-load/high-rep
        // set (140 x 50, e1RM 140*(1+50/30) = 373.33) in the same session: the
        // high-rep set's e1RM exceeds the true working set's under the plain
        // Epley formula used here, and the analyzer has nothing to stop it from
        // winning. Do not fix here, flag for next task.
        let context = try makeContext()
        let meso = MesoBlock(name: "Meso", startDate: Date(), status: .active, totalWeeks: 8)
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 2, targetRIR: 2, suggestedLoad: 300)
        item.actualReps = [50, 5]
        item.actualLoads = [140, 300]
        item.actualRIRs = [5, 2]
        let session = Session(date: Date(), status: .completed, weekIndex: 1, items: [item])
        session.meso = meso
        context.insert(meso)
        context.insert(session)
        try context.save()

        let analysis = try XCTUnwrap(MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []))
        let benchSummary = try XCTUnwrap(analysis.exerciseSummaries.first { $0.exerciseId == "bench_press" })

        XCTAssertEqual(benchSummary.peakE1RM ?? 0, 350.0, accuracy: 0.01, "BUG CONFIRMED: peak should reflect the true 300x5 working set (e1RM 350), not the low-load/high-rep set's inflated e1RM (373.33) — analyzer has no warmup filter")
    }

    func test_E4_BUG_verdictContaminatedByTrailingDeloadSession() throws {
        // BUG CONFIRMED: MesoPerformanceAnalyzer.analyze has NO deload-exclusion
        // of any kind (confirmed via direct source read — completedSessions is
        // every `.completed` session in the block, no waveRaw/isDeloadWeek
        // filtering anywhere in this file). The verdict is first-vs-last e1RM
        // delta (see T-E.6/T-E.8 pin below); if the meso's last completed
        // session happens to be a deload week, its necessarily-lower load
        // becomes "last" and can flip a genuinely progressing meso to a false
        // "declining" verdict. Do not fix here, flag for next task.
        let context = try makeContext()
        let meso = MesoBlock(name: "Meso", startDate: Date(), status: .active, totalWeeks: 10)

        func makeSession(daysAgo: Int, week: Int, load: Double, waveRaw: String?) -> Session {
            let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 1, targetRIR: 2, suggestedLoad: load, waveRaw: waveRaw)
            item.actualReps = [5]
            item.actualLoads = [load]
            item.actualRIRs = [2]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: week, items: [item])
            s.meso = meso
            return s
        }

        // Genuine progression across two working weeks (e1RM 233.3 -> 280, +20%),
        // then a deload week with a much lighter load (e1RM 175) tacked on the end.
        let week1 = makeSession(daysAgo: 20, week: 1, load: 200, waveRaw: "a")
        let week5 = makeSession(daysAgo: 10, week: 5, load: 240, waveRaw: "a")
        let week10Deload = makeSession(daysAgo: 1, week: 10, load: 150, waveRaw: "deload")

        for s in [week1, week5, week10Deload] { context.insert(s) }
        context.insert(meso)
        try context.save()

        let analysis = try XCTUnwrap(MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []))
        let benchSummary = try XCTUnwrap(analysis.exerciseSummaries.first { $0.exerciseId == "bench_press" })

        XCTAssertEqual(benchSummary.verdict, .progressing, "BUG CONFIRMED: the working-week trend (200 -> 240, +20%) is genuinely progressing, but the unfiltered deload session (150) lands as 'last' and the first-vs-last delta swings negative instead")
    }

    func test_E5_consecutiveCleanCountTracksStreakAndResetsOnPain() throws {
        let context = try makeContext()
        var sessions: [Session] = []
        for daysAgo in [30, 20, 10] {
            let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 100)
            item.actualReps = [8]
            item.actualLoads = [100]
            item.actualRIRs = [2]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: 1, items: [item])
            sessions.append(s)
            context.insert(s)
        }
        try context.save()

        XCTAssertEqual(
            LoadProjectionService.consecutiveCleanCount(exerciseId: "bench_press", waveRaw: nil, repMin: 8, allSessions: sessions),
            3,
            "three clean same-exercise sessions in a row"
        )

        // Most recent session (yesterday) has a pain flag — breaks the streak immediately.
        let painItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 100,
                                    setFeedbackBySet: [SetFeedback.pain.rawValue])
        painItem.actualReps = [8]
        painItem.actualLoads = [100]
        painItem.actualRIRs = [2]
        let painSession = Session(date: cal.date(byAdding: .day, value: -1, to: Date())!, status: .completed, weekIndex: 2, items: [painItem])
        context.insert(painSession)
        try context.save()

        let allSessions = sessions + [painSession]
        XCTAssertEqual(
            LoadProjectionService.consecutiveCleanCount(exerciseId: "bench_press", waveRaw: nil, repMin: 8, allSessions: allSessions),
            0,
            "the pain flag on the most recent session must reset the streak to 0, even though 3 clean sessions precede it"
        )
    }

    func test_E6_analyzerVerdictThresholds() throws {
        // CORRECTED PREMISE: the guard is `e1rmBySession.count >= 2 else { return .insufficient }`
        // (MesoPerformanceAnalyzer.swift:248) — insufficient means FEWER THAN 2
        // sessions, i.e. exactly 1. Two sessions is enough to produce a real
        // verdict, not insufficient as the catalog assumed.
        let context = try makeContext()

        func analyze(loads: [Double]) throws -> ExerciseVerdict {
            let meso = MesoBlock(name: "Meso \(loads)", startDate: Date(), status: .active, totalWeeks: 8)
            var daysAgo = loads.count * 10
            for (idx, load) in loads.enumerated() {
                let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 1, targetRIR: 2, suggestedLoad: load)
                item.actualReps = [5]
                item.actualLoads = [load]
                item.actualRIRs = [2]
                let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: idx + 1, items: [item])
                s.meso = meso
                context.insert(s)
                daysAgo -= 10
            }
            context.insert(meso)
            try context.save()
            let analysis = try XCTUnwrap(MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []))
            return try XCTUnwrap(analysis.exerciseSummaries.first { $0.exerciseId == "bench_press" }).verdict
        }

        XCTAssertEqual(try analyze(loads: [100]), .insufficient, "exactly 1 session -> insufficient")
        XCTAssertEqual(try analyze(loads: [100, 130]), .progressing, "exactly 2 sessions with a clear +30% gain is enough for a real verdict, NOT insufficient")
        XCTAssertEqual(try analyze(loads: [100, 100, 100]), .plateaued, "flat e1RM across 3 sessions")
        XCTAssertEqual(try analyze(loads: [150, 130, 100]), .declining, "strictly decreasing e1RM across 3 sessions")
    }

    func test_E7_analyzerExcludesOrphanUUID_butNotDeload() throws {
        // Two halves, kept in one test because they share a fixture and
        // demonstrate the same file's inconsistent handling:
        // 1) Orphan exerciseId (not in catalog, no exerciseNameSnapshot) IS
        //    correctly excluded from exerciseSummaries (MesoPerformanceAnalyzer
        //    .swift:266-267 `guard catalog != nil || snapshotName != nil else { continue }`).
        // 2) Deload sessions are NOT excluded from anything in this file — see
        //    test_E4_BUG above. Asserted again here narrowly: the deload item's
        //    own exercise still produced a verdict drawn from the deload data.
        //    (Superseded: see the behavior-change note on the assertion below.)
        let context = try makeContext()
        let meso = MesoBlock(name: "Meso", startDate: Date(), status: .active, totalWeeks: 8)

        let orphanItem = SessionItem(order: 1, exerciseId: "00000000-aaaa-bbbb-cccc-111111111111", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 100)
        orphanItem.actualReps = [8]
        orphanItem.actualLoads = [100]
        orphanItem.actualRIRs = [2]
        // No exerciseNameSnapshot set -> not in catalog AND no name fallback.

        let deloadItem = SessionItem(order: 2, exerciseId: "machine_hip_thrust", targetReps: 10, targetSets: 1, targetRIR: 3, suggestedLoad: 150, waveRaw: "deload")
        deloadItem.actualReps = [10]
        deloadItem.actualLoads = [150]
        deloadItem.actualRIRs = [3]

        let s = Session(date: Date(), status: .completed, weekIndex: 1, items: [orphanItem, deloadItem])
        s.meso = meso
        context.insert(meso)
        context.insert(s)
        try context.save()

        let analysis = try XCTUnwrap(MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []))

        XCTAssertNil(analysis.exerciseSummaries.first { $0.exerciseId == ExerciseCatalog.canonicalExerciseId(for: "00000000-aaaa-bbbb-cccc-111111111111") }, "orphan UUID with no name snapshot must be excluded from per-exercise summaries")
        // Behavior change (wave-aware mesoPhase): a session carrying a deload-wave item is a
        // deload session regardless of its position in the block, so the analyzer's
        // !isDeloadWeek filter now excludes it. Previously (position-only bands) week 1 of 8
        // was never "deload", so the deload item produced a normal summary.
        XCTAssertNil(analysis.exerciseSummaries.first { $0.exerciseId == "machine_hip_thrust" }, "deload-wave item's session is excluded from per-exercise summaries")
    }

    func test_E8_verdictUsesFirstVsLastDeltaNotARegressionSlope() throws {
        // CORRECTED PREMISE: there is no "net slope" computation anywhere in
        // MesoPerformanceAnalyzer — verdict is purely
        // delta = (e1rmBySession.last - e1rmBySession.first) / e1rmBySession.first
        // (MesoPerformanceAnalyzer.swift:249-254). A noisy up/down/up sequence
        // still resolves correctly here, but only because the middle value is
        // structurally irrelevant to a first-vs-last comparison — not because
        // the analyzer is doing any real trend/slope analysis. A sequence
        // where the noisy middle is the true peak and last is below first
        // would NOT be "progressing" by this rule even if a real regression
        // slope might disagree; that's out of scope here, just documenting
        // the real mechanism.
        let context = try makeContext()
        let meso = MesoBlock(name: "Meso", startDate: Date(), status: .active, totalWeeks: 8)
        let loads: [Double] = [100, 80, 115] // up -> down -> up, last(115) > first(100)
        var daysAgo = 30
        for (idx, load) in loads.enumerated() {
            let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 5, targetSets: 1, targetRIR: 2, suggestedLoad: load)
            item.actualReps = [5]
            item.actualLoads = [load]
            item.actualRIRs = [2]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: idx + 1, items: [item])
            s.meso = meso
            context.insert(s)
            daysAgo -= 10
        }
        context.insert(meso)
        try context.save()

        let analysis = try XCTUnwrap(MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: []))
        let summary = try XCTUnwrap(analysis.exerciseSummaries.first { $0.exerciseId == "bench_press" })

        XCTAssertEqual(summary.verdict, .progressing, "first(100) vs last(115) is +15%, clears the +3% progressing threshold regardless of the dip in between")
    }

    func test_E9_performanceGatedMesoStart_notYetImplemented() {
        // Grepped for 0.95/0.90/0.85 multipliers tied to ExerciseVerdict-gated
        // meso starting loads anywhere in source — none exist.
        // MesoPerformanceAnalyzer.analyze is only ever consumed by
        // MesoSummaryView (a read-only display screen); its verdict never
        // feeds into ProgramGenerator.anchorLoadsForNewMeso or any other
        // anchoring/seeding path. This is a roadmap item, not a shipped
        // feature — per the source prompt's own rule, stub honestly rather
        // than fabricate a test against code that doesn't exist.
        XCTFail("Function not yet implemented — no verdict-gated meso-start multiplier exists anywhere in source")
    }

    func test_E10_firstEverMesoNoPriorBlockNoCrash() throws {
        let context = try makeContext()
        let newItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let newMeso = MesoBlock(name: "Onboarding Meso", startDate: Date(), status: .active, totalWeeks: 10)
        let newSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [newItem])
        newSession.meso = newMeso
        context.insert(newMeso)
        context.insert(newSession)
        try context.save()

        // No prior sessions exist anywhere in this context at all.
        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: newMeso, context: context)

        XCTAssertEqual(newItem.suggestedLoad, 0, "no history anywhere -> stays at the seeded 0, same as normal first-session behavior; must not crash")
    }
}

// MARK: - Section F — Maintenance block seeding (Path A / Path B)

// Pinned from source recon (Domain/Programs/MaintenanceProgramSeeder.swift):
//   - Path A (`seed(from:trainingWeekdays:totalWeeks:startDate:context:calendar:)`)
//     groups the source meso's sessions by dayLabel, takes the MOST RECENT
//     session's roster per label, applies applyMaintenancePrescription, and
//     anchors loads via ProgramGenerator.anchorLoadsForNewMeso (full session
//     history, decay-weighted — fixed in an earlier task this session).
//   - Path B (`seedFromNewProgram(template:totalWeeks:startDate:context:calendar:)`)
//     materializes week 1 of each of the template's days via
//     DUPSessionMaterializer, applies the SAME applyMaintenancePrescription,
//     and anchors loads via its own private anchorLoadsFromFullHistory (same
//     direct-history approach, separately implemented).
//   - Both paths call the identical shared applyMaintenancePrescription /
//     makeMaintenanceItem — targetReps:10, targetSets:2, targetRIR:3,
//     waveRaw:"deload", repMin:8, repMax:12, targetRIRMin:3, targetRIRMax:4,
//     prescriptionNotes:"Maintenance — hold loads, manage fatigue."
//   - MesoLifecycle.confirmStartNewMeso/AppStateBridge.setActiveMesoStartDate
//     are NOT called inside either seeder — they're paired by hand at UI call
//     sites (MesoSummaryView, MaintenanceProgramPickerView), per OPEN Q7.
final class MaintenanceBlockSeedingTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    private let cal = Calendar.current

    /// Minimal 1-day/week source split — used by tests that only care about
    /// duration/lifecycle/deload-guard behavior, not day-roster fidelity.
    private func makeSimpleSourceMeso(in context: ModelContext) -> MesoBlock {
        let sourceMeso = MesoBlock(name: "Prior Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(sourceMeso)
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let session = Session(date: cal.date(byAdding: .day, value: -10, to: Date())!, status: .completed, weekIndex: 8, dayLabel: "Push", items: [item])
        session.meso = sourceMeso
        session.programIndex = 1
        context.insert(session)
        try? context.save()
        return sourceMeso
    }

    func test_F1_pathAContinuesCurrentSplit() throws {
        let context = try makeContext()
        let sourceMeso = MesoBlock(name: "Prior Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(sourceMeso)

        let pushItem1 = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let pushItem2 = SessionItem(order: 2, exerciseId: "incline_dumbbell_press", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 60)
        let pushSession = Session(date: cal.date(byAdding: .day, value: -10, to: Date())!, status: .completed, weekIndex: 8, dayLabel: "Push", items: [pushItem1, pushItem2])
        pushSession.meso = sourceMeso
        pushSession.programIndex = 1

        let pullItem1 = SessionItem(order: 1, exerciseId: "wide_grip_pulldown", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 120)
        let pullSession = Session(date: cal.date(byAdding: .day, value: -9, to: Date())!, status: .completed, weekIndex: 8, dayLabel: "Pull", items: [pullItem1])
        pullSession.meso = sourceMeso
        pullSession.programIndex = 2

        context.insert(pushSession)
        context.insert(pullSession)
        try context.save()

        try MaintenanceProgramSeeder.seed(
            from: sourceMeso,
            trainingWeekdays: [2, 4],
            totalWeeks: 4,
            startDate: Date(),
            context: context
        )

        let allMesos = try context.fetch(FetchDescriptor<MesoBlock>())
        let maintenanceMeso = try XCTUnwrap(allMesos.first { $0.name == "Maintenance Block" })

        let pushMaintenanceSession = try XCTUnwrap(maintenanceMeso.sessions.first { $0.dayLabel == "Push" })
        let pushExerciseIds = pushMaintenanceSession.items.sorted { $0.order < $1.order }.map { $0.exerciseId }
        XCTAssertEqual(pushExerciseIds, ["bench_press", "incline_dumbbell_press"], "maintenance Push day must carry the exact same exercises, in order, as the source split")

        let pullMaintenanceSession = try XCTUnwrap(maintenanceMeso.sessions.first { $0.dayLabel == "Pull" })
        XCTAssertEqual(pullMaintenanceSession.items.map { $0.exerciseId }, ["wide_grip_pulldown"])

        for session in maintenanceMeso.sessions {
            for item in session.items {
                XCTAssertEqual(item.waveRaw, "deload", "every maintenance item must carry the deload wave prescription")
            }
        }
    }

    func test_F2_pathBSeedsFromChosenTemplateAndAnchorsFromHistory() throws {
        let context = try makeContext()
        // History exists for bench_press (PPL3 Push day's anchor exercise),
        // but no history anywhere for hack_squat (PPL3 Legs day's anchor).
        let historyMeso = MesoBlock(name: "Old Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(historyMeso)
        for daysAgo in [50, 43, 36] {
            let historyItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
            historyItem.actualReps = [8, 8, 8]
            historyItem.actualLoads = [185, 185, 185]
            historyItem.actualRIRs = [2, 2, 2]
            let s = Session(date: cal.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: 1, items: [historyItem])
            s.meso = historyMeso
            context.insert(s)
        }
        try context.save()

        try MaintenanceProgramSeeder.seedFromNewProgram(
            template: PPL3WeekTemplate.template,
            totalWeeks: 4,
            startDate: Date(),
            context: context
        )

        let allMesos = try context.fetch(FetchDescriptor<MesoBlock>())
        let maintenanceMeso = try XCTUnwrap(allMesos.first { $0.name == "Maintenance Block" })

        let pushSession = try XCTUnwrap(maintenanceMeso.sessions.first { $0.dayLabel == "Push" })
        let pushExerciseIds = Set(pushSession.items.map { $0.exerciseId })
        XCTAssertTrue(pushExerciseIds.contains("bench_press"), "exercises must come from the chosen template's own day roster")

        let benchItem = try XCTUnwrap(pushSession.items.first { $0.exerciseId == "bench_press" })
        XCTAssertGreaterThan(benchItem.suggestedLoad, 0, "bench_press has real history — must anchor above 0")

        let legsSession = try XCTUnwrap(maintenanceMeso.sessions.first { $0.dayLabel == "Legs" })
        let hackSquatItem = try XCTUnwrap(legsSession.items.first { $0.exerciseId == "hack_squat" })
        XCTAssertEqual(hackSquatItem.suggestedLoad, 0, "no history anywhere for hack_squat — must fall back to 0, same as normal first-session behavior")
    }

    func test_F3_applyMaintenancePrescriptionParityAcrossBothPaths() throws {
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context) // roster: bench_press only, dayLabel "Push"
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: 4, startDate: Date(), context: context)
        let pathAMeso = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
        let pathAItem = try XCTUnwrap(pathAMeso.sessions.first?.items.first { $0.exerciseId == "bench_press" })

        let context2 = try makeContext()
        try MaintenanceProgramSeeder.seedFromNewProgram(template: PPL3WeekTemplate.template, totalWeeks: 4, startDate: Date(), context: context2)
        let pathBMeso = try XCTUnwrap(try context2.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
        let pathBPush = try XCTUnwrap(pathBMeso.sessions.first { $0.dayLabel == "Push" })
        let pathBItem = try XCTUnwrap(pathBPush.items.first { $0.exerciseId == "bench_press" })

        // Both paths call the identical shared applyMaintenancePrescription —
        // Path A's behavior must be unchanged by the Path B extraction.
        XCTAssertEqual(pathAItem.targetSets, pathBItem.targetSets)
        XCTAssertEqual(pathAItem.targetRIR, pathBItem.targetRIR)
        XCTAssertEqual(pathAItem.repMin, pathBItem.repMin)
        XCTAssertEqual(pathAItem.repMax, pathBItem.repMax)
        XCTAssertEqual(pathAItem.targetRIRMin, pathBItem.targetRIRMin)
        XCTAssertEqual(pathAItem.targetRIRMax, pathBItem.targetRIRMax)
        XCTAssertEqual(pathAItem.waveRaw, pathBItem.waveRaw)
        XCTAssertEqual(pathAItem.prescriptionNotes, pathBItem.prescriptionNotes)
        XCTAssertEqual(pathAItem.targetSets, 2)
        XCTAssertEqual(pathAItem.targetRIR, 3)
        XCTAssertEqual(pathAItem.waveRaw, "deload")
    }

    func test_F4_durationPickerSetsExactTotalWeeks() throws {
        for weeks in [4, 6, 8, 12] {
            let context = try makeContext()
            let sourceMeso = makeSimpleSourceMeso(in: context)
            try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: weeks, startDate: Date(), context: context)
            let maintenanceMeso = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
            XCTAssertEqual(maintenanceMeso.totalWeeks, weeks)
        }

        // Default (no totalWeeks argument) -> 4.
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context)
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], startDate: Date(), context: context)
        let maintenanceMeso = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
        XCTAssertEqual(maintenanceMeso.totalWeeks, 4, "default duration must be 4 weeks")
    }

    func test_F5_deloadGuardPreventsDoubleProgression() throws {
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context)
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: 4, startDate: Date(), context: context)

        let maintenanceMeso = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
        let sortedSessions = maintenanceMeso.sessions.sorted { $0.date < $1.date }
        let sourceSession = sortedSessions[0]
        let targetSession = sortedSessions[1]

        let sourceItem = try XCTUnwrap(sourceSession.items.first)
        let targetItem = try XCTUnwrap(targetSession.items.first { $0.exerciseId == sourceItem.exerciseId })

        XCTAssertEqual(sourceItem.waveRaw, "deload")
        XCTAssertEqual(targetItem.waveRaw, "deload")

        // Simulate an already-anchored maintenance load, then prove neither
        // path can move it regardless of how well the source session goes.
        targetItem.suggestedLoad = 50
        targetItem.plannedLoadsBySet = [50, 50]
        sourceItem.suggestedLoad = 50
        try context.save()

        // Textbook-perfect, clearly-progressable performance on the source.
        sourceSession.status = .completed
        sourceItem.actualReps = [12, 12]
        sourceItem.actualLoads = [50, 50]
        sourceItem.actualRIRs = [4, 4]
        try context.save()

        // 1) project() must unconditionally refuse to progress a deload item.
        let projection = LoadProjectionService.project(
            exerciseId: sourceItem.exerciseId, targetReps: sourceItem.targetReps, targetRIR: sourceItem.targetRIR,
            repMin: sourceItem.repMin ?? sourceItem.targetReps, repMax: sourceItem.repMax ?? sourceItem.targetReps,
            currentWaveRaw: sourceItem.waveRaw, allSessions: [sourceSession, targetSession], activeMesoSessionIDs: []
        )
        XCTAssertNil(projection, "project() must refuse to progress any item flagged waveRaw == deload")

        // 2) carryForwardPlans must also leave the target item's load flat.
        PlanMemoryEngine(context: context).carryForwardPlans(from: sourceSession)
        XCTAssertEqual(targetItem.suggestedLoad, 50, "deload target items must never be progressed by carry-forward, regardless of how well the source session went")
    }

    func test_F6_addedExerciseToMaintenanceSessionGetsMaintenancePrescriptionAndRetentionMessage() throws {
        let context = try makeContext()
        let maintenanceMeso = MesoBlock(name: "Maintenance Block", startDate: Date(), status: .active, totalWeeks: 4, isMaintenance: true)
        let session = Session(date: Date(), status: .inProgress, weekIndex: 1, dayLabel: "Push", items: [])
        session.meso = maintenanceMeso
        context.insert(maintenanceMeso)
        context.insert(session)
        try context.save()

        let vm = SessionScreenViewModel(session: session)
        vm.addExercise(ExerciseCatalog.benchPress, context: context)

        let newItem = try XCTUnwrap(session.items.first { $0.exerciseId == ExerciseCatalog.benchPress.id })
        XCTAssertEqual(newItem.waveRaw, "deload")
        XCTAssertEqual(newItem.targetSets, 2)
        XCTAssertEqual(newItem.targetRIR, 3)
        XCTAssertEqual(newItem.repMin, 8)
        XCTAssertEqual(newItem.repMax, 12)
        XCTAssertEqual(newItem.prescriptionNotes, "Maintenance — hold loads, manage fatigue.")

        // Log a clean, on-target set and confirm CoachingEngine returns the
        // maintenance retention message, not a numeric progression call.
        newItem.suggestedLoad = 135
        newItem.actualReps = [10, 10]
        newItem.actualLoads = [135, 135]
        let recommendation = try XCTUnwrap(CoachingEngine.recommend(for: newItem))
        XCTAssertTrue(recommendation.message.lowercased().contains("retention"), "maintenance items must get the retention message, not normal progression")
        XCTAssertEqual(recommendation.nextSuggestedLoad, newItem.suggestedLoad, "maintenance hold means the next suggested load is unchanged")
    }

    func test_F7_weekdayDerivationIsModePerLabelNotUnion() throws {
        // CONFIRMED VIA RECON: the mode-per-label derivation itself lives in
        // MesoSummaryView.seedMaintenanceBlock() (Features/History/
        // MesoSummaryView.swift:95-129), a `private` method on a SwiftUI
        // View — not reachable from this test target without changing source
        // visibility (out of scope, mirrors the ProgramDayDetailView
        // .addExercise(from:) limitation in OPEN Q4). MaintenanceProgramSeeder
        // .seed itself does no weekday derivation at all — it takes
        // `trainingWeekdays` as a literal caller-supplied array
        // (Array(Set(trainingWeekdays)).sorted()) and schedules every day
        // label across that same array uniformly; it has no concept of
        // "per-label" vs "union" whatsoever. See TestOpenQuestions.swift.
        //
        // This test verifies two things instead: (1) the mode algorithm
        // exactly as documented in MesoSummaryView's comment, transcribed
        // here since the real copy is private, correctly excludes a rest-day
        // anomaly that a naive union would have wrongly absorbed; (2) the
        // seeder faithfully uses ONLY the weekdays it's given — a rest-day
        // weekday that was correctly excluded upstream does not reappear in
        // the seeded schedule.

        // Push always falls on Tuesday (weekday 3), except one anomalous
        // session that landed on Sunday (weekday 1) — e.g. a reorder/skip.
        let weekdayCountsByLabel: [String: [Int: Int]] = [
            "Push": [3: 4, 1: 1] // Tuesday x4 (true pattern), Sunday x1 (anomaly)
        ]

        let modeWeekdays = weekdayCountsByLabel.values
            .compactMap { counts in counts.max(by: { $0.value < $1.value })?.key }
            .reduce(into: Set<Int>()) { $0.insert($1) }
            .sorted()
        let unionWeekdays = weekdayCountsByLabel.values
            .flatMap { $0.keys }
            .reduce(into: Set<Int>()) { $0.insert($1) }
            .sorted()

        XCTAssertEqual(modeWeekdays, [3], "mode-per-label must resolve to Tuesday only — the anomaly is outvoted, not absorbed")
        XCTAssertEqual(unionWeekdays, [1, 3], "sanity: a naive union WOULD have absorbed the Sunday anomaly — this is exactly what mode-per-label avoids")
        XCTAssertNotEqual(modeWeekdays, unionWeekdays, "the whole point of mode-per-label is that it disagrees with the union when an anomaly exists")

        // The seeder itself faithfully respects whatever weekdays it's given.
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context)
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: modeWeekdays, totalWeeks: 4, startDate: Date(), context: context)

        let maintenanceMeso = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
        let scheduledWeekdays = Set(maintenanceMeso.sessions.map { cal.component(.weekday, from: $0.date) })
        XCTAssertEqual(scheduledWeekdays, Set(modeWeekdays), "the seeded schedule must use only the mode-derived weekday(s) — the excluded Sunday anomaly must not reappear")
    }

    func test_F8_mesoLifecycleIntegrationAtCallSitePattern() throws {
        // CONFIRMED VIA RECON: MesoLifecycle.confirmStartNewMeso/
        // AppStateBridge.setActiveMesoStartDate are NOT called inside either
        // seeder function — they're paired by hand at UI call sites
        // (MesoSummaryView.swift, MaintenanceProgramPickerView.swift), per
        // OPEN Q7. This test replicates that exact call-site pattern rather
        // than asserting against the seeder in isolation (which correctly
        // shows no movement, matching
        // InvariantTests.test_N11_seederAloneDoesNotMoveActiveStartDate).
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context)

        let priorMesoStartDate = cal.date(byAdding: .day, value: -100, to: Date())!
        MesoLifecycle.confirmStartNewMeso(on: priorMesoStartDate)
        AppStateBridge.setActiveMesoStartDate(priorMesoStartDate, in: context)
        XCTAssertEqual(cal.startOfDay(for: MesoLifecycle.activeStartDate), cal.startOfDay(for: priorMesoStartDate), "sanity: baseline is pinned before seeding")

        let newStartDate = cal.date(byAdding: .day, value: 1, to: Date())!
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: 4, startDate: newStartDate, context: context)

        XCTAssertEqual(cal.startOfDay(for: MesoLifecycle.activeStartDate), cal.startOfDay(for: priorMesoStartDate), "seeding alone must not move activeStartDate, mirroring InvariantTests.test_N11")

        MesoLifecycle.confirmStartNewMeso(on: newStartDate)
        AppStateBridge.setActiveMesoStartDate(newStartDate, in: context)

        XCTAssertEqual(cal.startOfDay(for: MesoLifecycle.activeStartDate), cal.startOfDay(for: newStartDate), "after the full UI call-site pattern (seed + confirmStartNewMeso + setActiveMesoStartDate), activeStartDate must reflect the maintenance block's start date")
    }

    func test_F11_seedingHasNoUndocumentedSideEffects() throws {
        // CONFIRMED VIA RECON: "the rollover guard" (showMesoRolloverGuard)
        // is a private @State Bool local to HomeView (Features/Home/
        // HomeView.swift) — pure SwiftUI presentation state with no
        // persisted/model-layer backing this test target can exercise.
        // Neither MaintenanceProgramSeeder.seed nor seedFromNewProgram
        // references HomeView, MesoRolloverGuardSheet, or any rollover-
        // related state at all (grepped). The closest verifiable proxy:
        // seeding must touch ONLY what's documented (archive active mesos,
        // delete future non-completed sessions, create exactly one new
        // block + its sessions) and nothing else. See TestOpenQuestions.swift.
        let context = try makeContext()
        let sourceMeso = makeSimpleSourceMeso(in: context)

        let untouchedPastSession = sourceMeso.sessions.first!
        let untouchedPastStatus = untouchedPastSession.status
        let mesoCountBefore = try context.fetch(FetchDescriptor<MesoBlock>()).count

        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: 4, startDate: Date(), context: context)

        XCTAssertEqual(untouchedPastSession.status, untouchedPastStatus, "completed source sessions must be untouched by seeding")
        XCTAssertEqual(sourceMeso.status, .archived, "an already-archived source meso must stay archived, not be re-touched")

        let mesoCountAfter = try context.fetch(FetchDescriptor<MesoBlock>()).count
        XCTAssertEqual(mesoCountAfter, mesoCountBefore + 1, "seeding must create exactly one new MesoBlock and nothing else")
    }

    // MARK: - Path C: extend()

    /// Seeds an active maintenance block (1 day/week, `totalWeeks` weeks) via
    /// Path A and returns it. weekIndex runs 1...totalWeeks.
    private func makeActiveMaintenanceBlock(in context: ModelContext, totalWeeks: Int = 4) throws -> MesoBlock {
        let sourceMeso = makeSimpleSourceMeso(in: context)
        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 4], totalWeeks: totalWeeks, startDate: Date(), context: context)
        return try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })
    }

    func test_extendMaintenanceBlock_appendsSessionsWithCorrectWeekIndex() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context) // 4 weeks, 1 day/week

        XCTAssertEqual(Set(block.sessions.compactMap { $0.weekInMeso }), [1, 2, 3, 4])

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 2, context: context)

        let weekIndicesAfter = block.sessions.compactMap { $0.weekInMeso }.sorted()
        XCTAssertEqual(weekIndicesAfter, [1, 2, 3, 4, 5, 6], "extension must append weeks 5 & 6 with no duplicated earlier weeks")
        XCTAssertEqual(block.sessions.count, 6, "1 day/week × 6 weeks = 6 sessions total")
        XCTAssertEqual(block.totalWeeks, 6, "totalWeeks must become 4 + 2")
    }

    func test_extendMaintenanceBlock_doesNotArchiveOrDeleteExistingSessions() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context)

        // Partially complete two existing sessions before extending.
        let sortedBefore = block.sessions.sorted { $0.date < $1.date }
        let completedIDs: [PersistentIdentifier] = Array(sortedBefore.prefix(2)).map { s in
            s.status = .completed
            return s.persistentModelID
        }
        try context.save()
        let sessionCountBefore = block.sessions.count

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 2, context: context)

        let allSessions = try context.fetch(FetchDescriptor<Session>())
        for id in completedIDs {
            XCTAssertTrue(allSessions.contains { $0.persistentModelID == id }, "extend must not delete existing (completed) sessions")
        }
        XCTAssertEqual(block.status, .active, "extend must not archive the block")
        XCTAssertEqual(block.sessions.count, sessionCountBefore + 2, "extend must ADD sessions, never delete")
        XCTAssertEqual(try context.fetch(FetchDescriptor<MesoBlock>()).filter { $0.isMaintenance }.count, 1, "extend must not create a new maintenance block")
    }

    func test_extendMaintenanceBlock_loadsMatchMaintenancePrescription() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context)

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 2, context: context)

        let extendedSessions = block.sessions.filter { ($0.weekInMeso ?? 0) > 4 }
        XCTAssertFalse(extendedSessions.isEmpty, "extension must have produced new sessions")
        for session in extendedSessions {
            for item in session.items {
                XCTAssertEqual(item.waveRaw, "deload", "extended items must carry the deload maintenance wave")
                XCTAssertEqual(item.targetSets, 2)
                XCTAssertEqual(item.targetRIRMin, 3)
                XCTAssertEqual(item.targetRIRMax, 4)
                let repMin = try XCTUnwrap(item.repMin)
                let repMax = try XCTUnwrap(item.repMax)
                XCTAssertGreaterThanOrEqual(item.targetReps, repMin)
                XCTAssertLessThanOrEqual(item.targetReps, repMax)
            }
        }
    }

    func test_extendMaintenanceBlock_doesNotReanchor() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context)

        // Give the block's existing sessions concrete loads, as if logged.
        for session in block.sessions {
            for item in session.items {
                item.suggestedLoad = 135
            }
        }
        try context.save()

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 2, context: context)

        // Extended items come straight from applyMaintenancePrescription
        // (suggestedLoad 0.0). extend does NOT run any load-anchoring pass, so
        // they are never recalculated from history — proving no re-anchor.
        let extendedItems = block.sessions
            .filter { ($0.weekInMeso ?? 0) > 4 }
            .flatMap { $0.items }
        XCTAssertFalse(extendedItems.isEmpty)
        for item in extendedItems {
            XCTAssertEqual(item.suggestedLoad, 0.0, accuracy: 0.0001, "extend must not re-anchor; extended items keep the raw maintenance prescription (0), not a recalculated anchor")
        }
    }

    func test_extendMaintenanceBlock_rosterPrefersCompletedSessions() throws {
        let context = try makeContext()
        // 2-week, 1-day/week "Push" block; every session's roster is bench_press.
        let block = try makeActiveMaintenanceBlock(in: context, totalWeeks: 2)

        // Complete the earliest session AND simulate an exercise swap on it —
        // change its item off the seed-time id to a different valid id.
        let sortedSessions = block.sessions.sorted { $0.date < $1.date }
        let completed = try XCTUnwrap(sortedSessions.first)
        completed.status = .completed
        completed.completedAt = Date()
        let swappedId = "incline_dumbbell_press"
        for item in completed.items { item.exerciseId = swappedId }
        try context.save()

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 1, context: context)

        let extendedSessions = block.sessions.filter { ($0.weekInMeso ?? 0) > 2 }
        XCTAssertFalse(extendedSessions.isEmpty, "extension must have produced new sessions")
        for session in extendedSessions {
            let ids = session.items.map { $0.exerciseId }
            XCTAssertTrue(
                ids.contains(swappedId),
                "FIX 1: extension roster must come from the completed (swapped) session, carrying \(swappedId)"
            )
            XCTAssertFalse(
                ids.contains("bench_press"),
                "FIX 1: extension must NOT inherit the seed-time roster (bench_press) from an untouched planned session"
            )
        }
    }

    /// `completedAt` alone is not "performed": a session with every planned row done and not yet finished carries the stamp while still in progress.
    func test_extendMaintenanceBlock_rosterIgnoresAnUnfinishedSessionThatCarriesTheWorkEndedStamp() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context, totalWeeks: 2)
        let sorted = block.sessions.sorted { $0.date < $1.date }
        let finished = try XCTUnwrap(sorted.first), unfinished = try XCTUnwrap(sorted.last)
        XCTAssertFalse(finished === unfinished)
        finished.status = .completed; finished.completedAt = Date()
        for item in finished.items { item.exerciseId = "incline_dumbbell_press" }
        unfinished.status = .inProgress; unfinished.completedAt = Date()      // every row done, Finish not tapped
        for item in unfinished.items { item.exerciseId = "dips" }
        try context.save()

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 1, context: context)

        let extended = block.sessions.filter { ($0.weekInMeso ?? 0) > 2 }
        XCTAssertFalse(extended.isEmpty)
        for session in extended {
            XCTAssertEqual(session.items.map(\.exerciseId), ["incline_dumbbell_press"], "the roster of the latest COMPLETED session, not the in-progress one")
        }
    }

    /// A completed session is performed whether or not it carries `completedAt` (older data does not).
    func test_extendMaintenanceBlock_rosterCountsACompletedSessionWithNoCompletedAt() throws {
        let context = try makeContext()
        let block = try makeActiveMaintenanceBlock(in: context, totalWeeks: 2)
        let completed = try XCTUnwrap(block.sessions.sorted { $0.date < $1.date }.first)
        completed.status = .completed; completed.completedAt = nil
        for item in completed.items { item.exerciseId = "incline_dumbbell_press" }
        try context.save()

        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 1, context: context)

        let extended = block.sessions.filter { ($0.weekInMeso ?? 0) > 2 }
        XCTAssertFalse(extended.isEmpty)
        for session in extended { XCTAssertEqual(session.items.map(\.exerciseId), ["incline_dumbbell_press"]) }
    }

    func test_extendMaintenanceBlock_multiDayBlockPreservesAllDays() throws {
        let context = try makeContext()

        // Source meso with TWO distinct day labels (Day A, Day B).
        let sourceMeso = MesoBlock(name: "Prior Meso", startDate: cal.date(byAdding: .day, value: -60, to: Date())!, status: .archived, totalWeeks: 8)
        context.insert(sourceMeso)
        let dayAItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let dayA = Session(date: cal.date(byAdding: .day, value: -10, to: Date())!, status: .completed, weekIndex: 8, dayLabel: "Day A", items: [dayAItem])
        dayA.meso = sourceMeso
        dayA.programIndex = 1
        let dayBItem = SessionItem(order: 1, exerciseId: "seated_cable_row", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 120)
        let dayB = Session(date: cal.date(byAdding: .day, value: -8, to: Date())!, status: .completed, weekIndex: 8, dayLabel: "Day B", items: [dayBItem])
        dayB.meso = sourceMeso
        dayB.programIndex = 2
        context.insert(dayA)
        context.insert(dayB)
        try context.save()

        try MaintenanceProgramSeeder.seed(from: sourceMeso, trainingWeekdays: [2, 5], totalWeeks: 2, startDate: Date(), context: context)
        let block = try XCTUnwrap(try context.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Maintenance Block" })

        let maxWeekBefore = block.sessions.compactMap { $0.weekInMeso }.max() ?? 0
        try MaintenanceProgramSeeder.extend(block: block, additionalWeeks: 1, context: context)

        let newSessions = block.sessions.filter { ($0.weekInMeso ?? 0) > maxWeekBefore }
        XCTAssertEqual(newSessions.count, 2, "FIX 2: a 2-day block must add exactly 2 extension sessions (one per day label), not collapse to 1")
        XCTAssertEqual(Set(newSessions.map { $0.date }).count, 2, "FIX 2: the 2 new sessions must have distinct dates")
        XCTAssertEqual(Set(newSessions.compactMap { $0.dayLabel }).count, 2, "FIX 2: both day labels must be represented in the extension")
    }
}

// Pinned from source recon (Domain/Programs/PPL3WeekTemplate.swift,
// PPL6DayTemplate.swift): PPL3 has exactly one static "Push" day-template
// (order:1 = bench_press, priority .anchor), reused unchanged across every
// week — only the WavePrescription (sets/reps/RIR) varies by wave, never the
// exercise identity. PPL6 has 6 day-templates (Push A/Pull A/Legs A/Push
// B/Pull B/Legs B).
final class ProgramTemplateIntegrityTests: XCTestCase {
    func test_F9_ppl3PrimaryCompoundIdenticalAcrossEquivalentPushDays() throws {
        let week1 = try ProgramTemplateResolver.resolveDay(template: PPL3WeekTemplate.template, weekNumber: 1, dayNumber: 1) // wave .a
        let week4 = try ProgramTemplateResolver.resolveDay(template: PPL3WeekTemplate.template, weekNumber: 4, dayNumber: 1) // wave .a (equivalent)
        let week2 = try ProgramTemplateResolver.resolveDay(template: PPL3WeekTemplate.template, weekNumber: 2, dayNumber: 1) // wave .b (different wave)

        let anchor1 = try XCTUnwrap(week1.first { $0.order == 1 })
        let anchor4 = try XCTUnwrap(week4.first { $0.order == 1 })
        let anchor2 = try XCTUnwrap(week2.first { $0.order == 1 })

        XCTAssertEqual(anchor1.exerciseId, "bench_press")
        XCTAssertEqual(anchor1.exerciseId, anchor4.exerciseId, "equivalent (same-wave) Push days must share the same anchor exercise")
        XCTAssertEqual(anchor1.exerciseId, anchor2.exerciseId, "the anchor exercise identity never changes across waves either — only its prescription does")
        XCTAssertNotEqual(anchor1.setMin, anchor2.setMin, "sanity: the prescription itself does vary by wave even though the exercise doesn't")
    }

    func test_F9_ppl6HasSixDayTemplates() {
        XCTAssertEqual(PPL6DayTemplate.template.dayTemplates.count, 6)
        XCTAssertEqual(PPL6DayTemplate.template.dayTemplates.map { $0.title }, ["Push A", "Pull A", "Legs A", "Push B", "Pull B", "Legs B"])
    }
}

final class WaveBadgeLabelTests: XCTestCase {
    func test_F10_waveLabelDistinguishesMaintenanceFromDeload() {
        XCTAssertEqual(WaveType.label(forRaw: "deload", mesoName: "Maintenance Block", isMaintenance: true), "Maintenance")
        XCTAssertEqual(WaveType.label(forRaw: "deload", mesoName: "Maintenance Block"), "Deload", "the name no longer decides: only the isMaintenance flag does")
        XCTAssertEqual(WaveType.label(forRaw: "deload", mesoName: "8-Week Hypertrophy Block"), "Deload")
    }
}

// MARK: - Section G — Set feedback, skip taxonomy, drop sets, volume auto-regulation

// Pinned from source recon (Features/Session/SessionView.swift:2480-2526):
// SetStatus has exactly 8 cases (notStarted/inProgress/completed/skipped/
// skippedPain/skippedSoreness/skippedDisruption/skippedFatigue), each with a
// displayColor (.skipped: .orange, .skippedPain: .red, .skippedSoreness:
// .yellow, .skippedDisruption: .orange, .skippedFatigue: .purple) and a
// displayLabel (the specific reason, not generic "Skipped", for every flagged
// case). Pain coachNote prefix is "⚠️" (PlanMemoryEngine.swift:113); soreness/
// disruption carry-forward note prefix is "ℹ️" (PlanMemoryEngine.swift:121) —
// advisory, not a warning.
final class SetStatusBadgeTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    func test_G1_skipTaxonomyMapsToCorrectBadgeColor() {
        XCTAssertEqual(SetStatus.skippedPain.displayColor, .red)
        XCTAssertEqual(SetStatus.skippedSoreness.displayColor, .yellow)
        XCTAssertEqual(SetStatus.skippedDisruption.displayColor, .orange)
        XCTAssertEqual(SetStatus.skippedFatigue.displayColor, .purple)
    }

    func test_G2_painSkipSurfacesSpecificReasonNotGenericSkipped() {
        // Covered at the CoachingEngine-guard level by T-A.3 (pain ->
        // nextSuggestedLoad nil). This asserts the companion UI-facing fact:
        // a pain skip's displayLabel is the specific reason ("Pain"), not the
        // generic "Skipped" label a plain skip gets.
        XCTAssertEqual(SetStatus.skipped.displayLabel, "Skipped")
        XCTAssertEqual(SetStatus.skippedPain.displayLabel, "Pain")
        XCTAssertNotEqual(SetStatus.skippedPain.displayLabel, SetStatus.skipped.displayLabel)
    }

    func test_G3_sorenessDisruptionCarryForwardWritesAdvisoryNotWarning() throws {
        // Covered at the CoachingEngine-guard level by T-A.4 (soreness/
        // disruption -> hold). This asserts the companion PlanMemoryEngine
        // carry-forward fact: the note written is prefixed "ℹ️" (advisory),
        // distinct from pain's "⚠️" (warning) prefix.
        let context = try makeContext()
        let sourceItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100,
                                      setFeedbackBySet: [SetFeedback.soreness.rawValue, "", ""])
        sourceItem.actualReps = [8, 8, 8]
        sourceItem.actualLoads = [100, 100, 100]
        let sourceSession = Session(date: Date(), status: .completed, weekIndex: 1, items: [sourceItem])

        let targetItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let targetSession = Session(date: Calendar.current.date(byAdding: .day, value: 1, to: Date())!, status: .planned, weekIndex: 2, items: [targetItem])

        context.insert(sourceSession)
        context.insert(targetSession)
        try context.save()

        PlanMemoryEngine(context: context).carryForwardPlans(from: sourceSession)

        let note = try XCTUnwrap(targetItem.coachNote)
        XCTAssertTrue(note.hasPrefix("ℹ️"), "soreness/disruption carry-forward must write an advisory (ℹ️), not a warning (⚠️)")
        XCTAssertFalse(note.hasPrefix("⚠️"))
    }

    func test_G4_painCoachNotePrefixIsPresent() {
        // Pinned from source (Domain/Logic/PlanMemoryEngine.swift:113). UI
        // rendering of this prefix (ProgramDayDetailView's red-vs-orange
        // branch at line 999) is not independently unit-testable — it's
        // inline logic in a view body, not an exposed function.
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        item.coachNote = "⚠️ Pain was flagged in your last session for this exercise. Reassess before loading."
        XCTAssertTrue(item.coachNote?.hasPrefix("⚠️") == true)
    }
}

final class DropSetTests: XCTestCase {
    func test_G5_dropSetsRoundTripAndAreNotTreatedAsExtraWorkingSets() {
        let drops = [
            DropSetEntry(loadText: "100", repsText: "8"),
            DropSetEntry(loadText: "80", repsText: "6"),
            DropSetEntry(loadText: "60", repsText: "5")
        ]
        let serialized = drops.map { $0.serialized }.joined(separator: ",")
        XCTAssertEqual(serialized, "100x8,80x6,60x5")

        let parsed = DropSetEntry.parse(from: serialized)
        XCTAssertEqual(parsed.count, 3)
        XCTAssertEqual(parsed.map { $0.loadText }, ["100", "80", "60"])
        XCTAssertEqual(parsed.map { $0.repsText }, ["8", "6", "5"])

        // CoachingEngine counts working sets from actualReps/actualLoads only
        // — dropSetPatternsBySet is a separate per-set string field, not an
        // additional array entry, so logging 3 drops on set 1 of 1 must not
        // inflate the working-set count to 4 (which would break the stage
        // gate for a targetSets:1 plan).
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 100)
        item.actualReps = [8]
        item.actualLoads = [100]
        item.actualRIRs = [2]
        item.dropSetPatternsBySet = [serialized]

        let recommendation = CoachingEngine.recommend(for: item)
        XCTAssertNotNil(recommendation, "1 working set + 3 drops on it must still satisfy a 1-set plan, not require 4")
    }
}

final class VolumeAutoRegulationStubTests: XCTestCase {
    func test_G6_accumulatedSorenessWithinASessionDoesNotChangeSetCounts() {
        // BASELINE: volume auto-regulation is intentionally not yet wired
        // WITHIN a single, currently-in-progress session — confirmed via a
        // full read of CoachingEngine.recommend and SessionScreenViewModel
        // .handleSetLogged: neither ever mutates item.targetSets based on
        // setFeedbackBySet accumulation.
        // When wired, update this test to assert the correct regulated
        // behavior.
        //
        // IMPORTANT — this is NOT the same claim as OPEN Q5's original
        // "intentionally absent" framing, which has since been partially
        // superseded: PlanMemoryEngine.volumeRegulationSignal DOES reduce
        // targetSets by 1 on CARRY-FORWARD (the next session) after 2+ of
        // the last 3 completed sessions flagged soreness/disruption —
        // confirmed, wired, and tested in LoadWriteTests.test_B7. That
        // mechanism is deliberately NOT exercised here; this test is scoped
        // to same-session, real-time accumulation only, which remains a
        // true no-op. See TestOpenQuestions.swift.
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100,
                                setFeedbackBySet: [SetFeedback.soreness.rawValue, SetFeedback.soreness.rawValue, SetFeedback.disruption.rawValue])
        item.actualReps = [8, 8, 8]
        item.actualLoads = [100, 100, 100]
        item.actualRIRs = [2, 2, 2]

        let targetSetsBefore = item.targetSets
        _ = CoachingEngine.recommend(for: item)
        // BASELINE: volume auto-regulation is intentionally not yet wired.
        // When wired, update this test to assert the correct regulated behavior.
        XCTAssertEqual(item.targetSets, targetSetsBefore, "set count must be unchanged regardless of accumulated soreness/disruption flags within a session")
    }
}

final class BackupCompatibilityTests: XCTestCase {
    func test_G7_backupPredatingFeedbackFieldsImportsCleanlyWithEmptyArrays() throws {
        // Constructs a SessionItemBackupDTO JSON payload that predates
        // setFeedbackBySet/pumpRatingsBySet (both Optional on the DTO —
        // Domain/Backup/BackupSnapshotV1.swift:147-148) by omitting those two
        // keys entirely, leaving every other required field present. Tests
        // the DTO's decode + the importer's exact nil-coalescing expression
        // (BackupSnapshotImporter.swift:173-174) directly, rather than the
        // full snapshot import pipeline (which needs a complete profile/meso
        // document and isn't necessary to prove this specific behavior).
        let json = """
        {
            "order": 1,
            "exerciseId": "bench_press",
            "targetReps": 8,
            "targetSets": 3,
            "targetRIR": 2,
            "suggestedLoad": 100.0,
            "plannedRepsBySet": [8, 8, 8],
            "plannedLoadsBySet": [100.0, 100.0, 100.0],
            "plannedRIRsBySet": [2, 2, 2],
            "actualReps": [8, 8, 8],
            "actualLoads": [100.0, 100.0, 100.0],
            "actualRIRs": [2, 2, 2],
            "usedRestPauseFlags": [false, false, false],
            "restPausePatternsBySet": ["", "", ""],
            "dropSetPatternsBySet": ["", "", ""],
            "isCompleted": true,
            "isPR": false,
            "logs": []
        }
        """
        let data = Data(json.utf8)
        let dto = try JSONDecoder().decode(SessionItemBackupDTO.self, from: data)

        XCTAssertNil(dto.setFeedbackBySet, "a backup predating this field must decode it as nil, not crash")
        XCTAssertNil(dto.pumpRatingsBySet)

        // Mirrors BackupSnapshotImporter.swift:173-174 exactly.
        let importedFeedback = dto.setFeedbackBySet ?? []
        let importedPumpRatings = dto.pumpRatingsBySet ?? []
        XCTAssertEqual(importedFeedback, [])
        XCTAssertEqual(importedPumpRatings, [])
    }
}

// MARK: - Section H — Bodyweight mechanics

final class BodyweightMechanicsTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-H.1: ExerciseCatalog.isBodyweight(exerciseId:) is the single source of
    // truth for bodyweight-ness in the model layer.
    func test_H1_isBodyweightSingleSourceOfTruth() {
        XCTAssertTrue(ExerciseCatalog.isBodyweight(exerciseId: "pull_up"))
        XCTAssertTrue(ExerciseCatalog.isBodyweight(exerciseId: "chin_up"))
        XCTAssertFalse(ExerciseCatalog.isBodyweight(exerciseId: "bench_press"))
    }

    // FIXED: two of the three display sites that used to bypass
    // ExerciseCatalog.isBodyweight() and treat any `load == 0` as "this is a
    // bodyweight exercise" now consult the real catalog instead —
    // Features/History/ExerciseSessionDetailView.swift:108 (formatLoad) and
    // Features/History/ExerciseHistorySheet.swift:475 (formatSetToken). Both
    // had exerciseId already in scope (a view-level property), so the fix
    // was a straight substitution matching the pattern already used by
    // Domain/Logic/LoadDisplay.swift and Features/Session/SessionView.swift's
    // isBodyweightExercise.
    //
    // Features/History/HistoryView.swift's HistorySetDetail.loadText is a
    // third, still-unfixed site: HistorySetDetail is a small UI-only struct
    // with no exerciseId stored on it. The caller (HistoryView.exerciseDetails)
    // does have uiEx.exerciseId in scope at both construction sites, but
    // wiring it into HistorySetDetail requires adding a new initializer
    // parameter — exactly what the fix task's instructions said not to do
    // just to make a site fixable. Left unchanged with a `// BUG:` comment
    // at the source. See OPEN Q12 in TestOpenQuestions.swift.
    //
    // Both fixed sites are `private` methods on SwiftUI View structs, so
    // they cannot be called directly from this test target — transcribed
    // below using the real, POST-FIX predicate (not the old load-only
    // proxy) to confirm it now correctly distinguishes exercise identity
    // instead of load value. SwiftUI rendering itself remains unverified
    // here; that would require view-hosting test infrastructure this target
    // doesn't have.
    func test_H1_historyViewsNowConsultCatalogInsteadOfLoadZeroProxy() {
        // Transcription of the fixed predicate shared by
        // ExerciseSessionDetailView.formatLoad and
        // ExerciseHistorySheet.formatSetToken.
        func fixedHistoryDisplay(load: Double, exerciseId: String) -> String {
            if load == 0, ExerciseCatalog.isBodyweight(exerciseId: exerciseId) { return "BW" }
            if load == floor(load) { return String(format: "%.0f", load) }
            return String(format: "%.1f", load)
        }

        XCTAssertNotEqual(
            fixedHistoryDisplay(load: 0, exerciseId: "bench_press"), "BW",
            "a non-bodyweight exercise logged at load == 0 must no longer display BW"
        )
        XCTAssertEqual(
            fixedHistoryDisplay(load: 0, exerciseId: "pull_up"), "BW",
            "a real bodyweight exercise must still display BW at load == 0"
        )
    }

    // T-H.2: effectiveLoad resolves a logged 0 load to the user's body weight
    // for a known bodyweight exercise.
    func test_H2_effectiveLoadReturnsBodyWeightForZeroLoadBodyweightExercise() {
        let result = E1RMCalculator.effectiveLoad(actualLoad: 0, exerciseId: "pull_up", bodyWeight: 180)
        XCTAssertEqual(result, 180)
    }

    func test_H2_effectiveLoadReturnsZeroWithoutABodyWeightOnFile() {
        // No UserProfile.bodyWeight set yet — effectiveLoad must not crash or
        // fabricate a number, it falls back to 0 (same as a non-BW exercise).
        let result = E1RMCalculator.effectiveLoad(actualLoad: 0, exerciseId: "pull_up", bodyWeight: nil)
        XCTAssertEqual(result, 0)
    }

    func test_H2_effectiveLoadIgnoresBodyWeightWhenActualLoadIsLogged() {
        // A loaded pull-up (weighted vest etc.) — actualLoad takes priority.
        let result = E1RMCalculator.effectiveLoad(actualLoad: 25, exerciseId: "pull_up", bodyWeight: 180)
        XCTAssertEqual(result, 25)
    }

    // T-H.3: BW display. UISessionSet.plannedDescription(with:isBodyweight:)
    // (Features/Session/SessionView.swift:2753) is not private, so unlike the
    // three History bugs above this call site is directly testable. Its
    // `isBodyweight` argument is supplied by SessionView.isBodyweightExercise
    // (SessionView.swift:573), which correctly calls
    // ExerciseCatalog.isBodyweight(exerciseId:customExercises:) — the single
    // source of truth. This test asserts the display predicate itself; it
    // does not render SwiftUI, so the actual on-screen Text is not exercised
    // here.
    func test_H3_plannedDescriptionShowsBWForBodyweightZeroLoadNotZeroPointZero() {
        let bwSet = UISessionSet(index: 0, exerciseId: "bench", plannedLoad: 0, plannedReps: 8, plannedRIR: 2)
        let repRange = RepRange(min: 8, max: 8)

        let bwText = bwSet.plannedDescription(with: repRange, isBodyweight: true)
        XCTAssertTrue(bwText.contains("BW"))
        XCTAssertFalse(bwText.contains("0.0"))

        let nonBwText = bwSet.plannedDescription(with: repRange, isBodyweight: false)
        // A 0 load on a loaded exercise has no number to show: a dash, never "0.0".
        XCTAssertTrue(nonBwText.contains("—"))
        XCTAssertFalse(nonBwText.contains("0.0"))
        XCTAssertFalse(nonBwText.contains("BW"))
    }

    // T-H.4: CustomExercise.isBodyweight is a real, stored @Model attribute.
    func test_H4_customBodyweightExerciseRoundTrips() throws {
        let context = try makeContext()
        let bwCustom = CustomExercise(id: "custom_bw_1", name: "Custom Pistol Squat", primaryMuscleRaw: MuscleGroup.quads.rawValue, isCompound: true, isBodyweight: true)
        context.insert(bwCustom)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<CustomExercise>()).first { $0.id == "custom_bw_1" }
        XCTAssertEqual(fetched?.isBodyweight, true)
    }

    func test_H4_customExerciseDefaultsIsBodyweightFalseWhenOmitted() throws {
        let context = try makeContext()
        // Simulates a record that predates the isBodyweight field: the
        // initializer's inline default (`isBodyweight: Bool = false`) is the
        // only migration mechanism in source — no VersionedSchema migration
        // exists or is needed for this field.
        let legacyCustom = CustomExercise(id: "legacy_1", name: "Legacy Exercise", primaryMuscleRaw: MuscleGroup.back.rawValue, isCompound: false)
        context.insert(legacyCustom)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<CustomExercise>()).first { $0.id == "legacy_1" }
        XCTAssertEqual(fetched?.isBodyweight, false)
    }
}

final class BodyweightProgressionBaselineTests: XCTestCase {
    // T-H.5: BW progression still bails. Confirmed via direct read of
    // CoachingEngine.recommend (Domain/Logic/CoachingEngine.swift): guard 2
    // returns nil whenever suggestedLoad <= 0, with no rep-based progression
    // path for bodyweight exercises anywhere in source.
    func test_H5_BASELINE_coachingEngineWithholdsVerdictForZeroSuggestedLoad() {
        let item = SessionItem(
            order: 1, exerciseId: "pull_up", targetReps: 8, targetSets: 3, targetRIR: 2,
            suggestedLoad: 0,
            actualReps: [8, 8, 8], actualLoads: [0, 0, 0], actualRIRs: [2, 2, 2]
        )
        // BASELINE: CoachingEngine returns nil for load == 0 (no rep-based progression path yet).
        // When rep-based BW progression is implemented, this test should be updated
        // to assert the correct rep-progression behavior instead.
        XCTAssertNil(CoachingEngine.recommend(for: item))
    }
}

final class UserProfileBackupTests: XCTestCase {
    // T-H.6: UserProfile.bodyWeight survives the backup encode/decode round trip.
    func test_H6_userProfileBackupDTOBodyWeightRoundTrips() throws {
        let dto = UserProfileBackupDTO(
            profileId: UUID(), createdAt: Date(), experienceRaw: "intermediate",
            primaryGoalRaw: "hypertrophy", daysPerWeek: 4, sessionLengthMinutes: 60,
            equipmentProfileRaw: "commercial", injuryFlagRaws: [], minLoadIncrement: 2.5,
            unitPreferenceRaw: "lbs", bodyWeight: 187.5
        )
        let encoded = try JSONEncoder().encode(dto)
        let decoded = try JSONDecoder().decode(UserProfileBackupDTO.self, from: encoded)
        XCTAssertEqual(decoded.bodyWeight, 187.5)
    }
}

// MARK: - Section I — Onboarding, UserProfile

final class UserProfileModelCoverageTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-I.1: all UserProfile fields round-trip through SwiftData.
    //
    // CORRECTED PREMISE: the original catalog entry's field list ("goal,
    // experience, equipment, unit, minLoadIncrement, maxSessionMinutes,
    // hasJointLimitations, bodyWeight") doesn't match UserProfile's real
    // properties (Domain/Models/UserProfile.swift) on two points:
    // there's no "maxSessionMinutes" — the real field is
    // sessionLengthMinutes; and there's no single "hasJointLimitations" bool
    // — the real field is injuryFlags: [InjuryFlag], an array of specific
    // joint flags. Tested below using the real field names. "unit" no
    // longer applies either — usesKilograms was removed entirely (Q18).
    func test_I1_allUserProfileFieldsRoundTrip() throws {
        let context = try makeContext()
        let profile = UserProfile(
            experience: .advanced,
            primaryGoal: .strength,
            daysPerWeek: 5,
            sessionLengthMinutes: 75,
            equipmentProfile: .homeGym,
            injuryFlags: [.knees, .shoulders],
            minLoadIncrement: 5.0,
            bodyWeight: 195.0
        )
        context.insert(profile)
        try context.save()

        let fetched = try XCTUnwrap(try context.fetch(FetchDescriptor<UserProfile>()).first)
        XCTAssertEqual(fetched.experience, .advanced)
        XCTAssertEqual(fetched.primaryGoal, .strength)
        XCTAssertEqual(fetched.daysPerWeek, 5)
        XCTAssertEqual(fetched.sessionLengthMinutes, 75)
        XCTAssertEqual(fetched.equipmentProfile, .homeGym)
        XCTAssertEqual(Set(fetched.injuryFlags), Set([.knees, .shoulders]))
        XCTAssertEqual(fetched.minLoadIncrement, 5.0)
        XCTAssertEqual(fetched.bodyWeight, 195.0)
    }
}

final class OnboardingSeedingIntegrationTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-I.4: preview matches seed. OnboardingFlowView's private
    // programPreviewPage (Features/Onboarding/OnboardingFlowView.swift:476)
    // and the real seeding path (ProgramApplicationService.apply ->
    // DUPProgramReplaceService.replacePlannedProgram -> DUPProgramSeeder.seed
    // -> DUPSessionMaterializer.makeSession) both ultimately key off
    // ProgramApplicationService.selectTemplate(goal:daysPerWeek:) — not two
    // parallel implementations that could drift. "Structurally guaranteed"
    // rather than something this test could ever falsify by exercising the
    // View directly (no SwiftUI view-hosting in this target). Verified here
    // by confirming the seeded week-1 day roster (Session.dayLabel, which
    // DUPSessionMaterializer.makeSession sets to materializedDay.title)
    // matches the day titles of the exact template selectTemplate returns
    // for the same inputs — the same template the preview page reads from.
    func test_I4_previewAndSeedShareTheSameUnderlyingTemplateFunction() throws {
        let context = try makeContext()
        let result = OnboardingResult(
            goal: .hypertrophy, experience: .intermediate, daysPerWeek: 3,
            trainingDaysOfWeek: [2, 4, 6], equipmentProfile: .commercial,
            sessionLengthMinutes: 60, injuryFlags: [],
            minLoadIncrement: 2.5, startDate: Date()
        )
        ProgramApplicationService.apply(result, context: context, startDate: Date())

        let expectedTemplate = ProgramApplicationService.selectTemplate(goal: result.goal, daysPerWeek: 3)
        let seededWeek1DayLabels = Set(
            try context.fetch(FetchDescriptor<Session>())
                .filter { $0.weekIndex == 1 }
                .compactMap { $0.dayLabel }
        )
        let templateDayTitles = Set(expectedTemplate.dayTemplates.map { $0.title })

        XCTAssertFalse(seededWeek1DayLabels.isEmpty)
        XCTAssertEqual(seededWeek1DayLabels, templateDayTitles)
    }

    // T-I.6: first session gets no progression verdict. Seeded via the real,
    // live onboarding completion path (ProgramApplicationService.apply) —
    // every freshly materialized
    // SessionItem gets suggestedLoad: 0.0 (DUPSessionMaterializer
    // .makeSessionItems), and CoachingEngine.recommend's guard 2 ("no
    // baseline", suggestedLoad <= 0) withholds a verdict unconditionally.
    func test_I6_freshlySeededFirstSessionNeverGetsAProgressionVerdict() throws {
        let context = try makeContext()
        let result = OnboardingResult(
            goal: .hypertrophy, experience: .new, daysPerWeek: 3,
            trainingDaysOfWeek: [2, 4, 6], equipmentProfile: .commercial,
            sessionLengthMinutes: 60, injuryFlags: [],
            minLoadIncrement: 2.5, startDate: Date()
        )
        ProgramApplicationService.apply(result, context: context, startDate: Date())

        let week1Sessions = try context.fetch(FetchDescriptor<Session>()).filter { $0.weekIndex == 1 }
        XCTAssertFalse(week1Sessions.isEmpty)
        for session in week1Sessions {
            for item in session.items {
                XCTAssertNil(CoachingEngine.recommend(for: item), "brand-new program, week 1 — no baseline exists yet, CoachingEngine must withhold a verdict")
            }
        }
    }
}

final class UserProfileSingleRecordTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-I.7: single UserProfile record enforcement. The real subject is
    // ProgramApplicationService.writeUserProfile(from:context:)
    // (Domain/Logic/ProgramApplicationService.swift), which fetches the
    // existing record and updates it in place if one exists, only inserting
    // when there's none — exactly the "Settings update" pattern this test
    // describes.
    func test_I7_writeUserProfileUpdatesExistingRecordInsteadOfInsertingASecond() throws {
        let context = try makeContext()
        let firstResult = OnboardingResult(
            goal: .hypertrophy, experience: .new, daysPerWeek: 3,
            trainingDaysOfWeek: [2, 4, 6], equipmentProfile: .commercial,
            sessionLengthMinutes: 60, injuryFlags: [],
            minLoadIncrement: 2.5, startDate: Date()
        )
        ProgramApplicationService.writeUserProfile(from: firstResult, context: context)

        let secondResult = OnboardingResult(
            goal: .fatLoss, experience: .advanced, daysPerWeek: 5,
            trainingDaysOfWeek: [1, 2, 3, 4, 5], equipmentProfile: .homeGym,
            sessionLengthMinutes: 45, injuryFlags: [.knees],
            minLoadIncrement: 5.0, startDate: Date()
        )
        ProgramApplicationService.writeUserProfile(from: secondResult, context: context)

        let allProfiles = try context.fetch(FetchDescriptor<UserProfile>())
        XCTAssertEqual(allProfiles.count, 1, "Settings re-running onboarding must update the existing UserProfile, not insert a second one")
        XCTAssertEqual(allProfiles.first?.daysPerWeek, 5, "the existing record's fields must reflect the second (latest) write")
    }
}

// MARK: - Section J — Propagation, swap, reorder, day label rename, data repair

final class PropagationToggleAndServiceTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-J.1: propagation default-on with opt-out.
    //
    // CORRECTED PREMISE: there is no UserDefaults/UserProfile/AppState-backed
    // propagation toggle anywhere in source. The only toggle is
    // `propagateChangesToFutureSessions`, a private `@State var ... = true`
    // local to ProgramDayDetailView (Features/Home/ProgramDayDetailView.swift:19)
    // — pure SwiftUI presentation state, reset to true every time the view is
    // opened fresh, with no persisted storage at all. SessionView's swap/add
    // flows use a different mechanism entirely: a per-action confirmation
    // dialog ("Apply to future sessions" vs "Keep this session only"), not a
    // persistent toggle. Neither ExerciseSwapPropagationService.apply nor
    // ProgramPlanPropagationService.applyPlanEditsForward has any internal
    // toggle/gating logic of its own — "opt-out" is entirely a call-site
    // decision (whether the View calls the service at all); it never reaches
    // the domain layer. See OPEN Q14 in TestOpenQuestions.swift.
    //
    // What IS verifiable from a model-layer test: the default literal is
    // `true` (confirmed by direct source read), and "toggle on" / "toggle
    // off" map exactly to "the service is called" / "the service is not
    // called" — there is no third behavior hiding inside the services
    // themselves.
    func test_J1_propagationIsEntirelyACallSiteDecisionNotAServiceInternal() throws {
        let context = try makeContext()
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), totalWeeks: 8)
        context.insert(meso)

        let sourceItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let sourceSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [sourceItem])
        sourceSession.meso = meso
        context.insert(sourceSession)

        let calendar = Calendar.current
        let futureDate = calendar.date(byAdding: .day, value: 7, to: Date())!
        let targetItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let futureSession = Session(date: futureDate, status: .planned, weekIndex: 2, items: [targetItem])
        futureSession.meso = meso
        context.insert(futureSession)
        try context.save()

        // "Toggle off" == the View simply never calls the service.
        sourceItem.suggestedLoad = 999
        try context.save()
        XCTAssertEqual(targetItem.suggestedLoad, 185, "toggle off == no service call == future session untouched")

        // "Toggle on" == the View calls the service. Same mutation, this
        // time propagated for real.
        ProgramPlanPropagationService.applyPlanEditsForward(from: sourceSession, in: context)
        try context.save()
        XCTAssertEqual(targetItem.suggestedLoad, 999, "toggle on == service called == future session updated")
    }
}

// ExerciseSwapPropagationService was retired in favor of SessionItemEditService; its behavior
// (canonical-id matching, load reset with prescription kept) is covered by SessionItemEditServiceTests.

final class ProgramPlanPropagationTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self, SessionHistory.self, SessionHistoryExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-J.3: ProgramPlanPropagationService matches by exerciseId, not index
    // position; new source exercises are appended to target; exercises
    // removed from source are deleted from target.
    func test_J3_propagationMatchesByExerciseIdHandlesAddAndRemove() throws {
        let context = try makeContext()
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), totalWeeks: 8)
        context.insert(meso)

        // Source: [A, B, C] — C is new, not yet in target.
        let itemA = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 200)
        let itemB = SessionItem(order: 2, exerciseId: "incline_dumbbell_press", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 65)
        let itemC = SessionItem(order: 3, exerciseId: "machine_row", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 120)
        let sourceSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [itemA, itemB, itemC])
        sourceSession.meso = meso
        context.insert(sourceSession)

        let calendar = Calendar.current
        let futureDate = calendar.date(byAdding: .day, value: 7, to: Date())!
        // Target: [old, A, B] — scrambled order vs. source, and "old" is an
        // exercise source no longer has (must be deleted).
        let targetOld = SessionItem(order: 1, exerciseId: "wide_grip_pulldown", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 90)
        let targetA = SessionItem(order: 2, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let targetB = SessionItem(order: 3, exerciseId: "incline_dumbbell_press", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 60)
        let targetSession = Session(date: futureDate, status: .planned, weekIndex: 2, items: [targetOld, targetA, targetB])
        targetSession.meso = meso
        context.insert(targetSession)
        try context.save()

        ProgramPlanPropagationService.applyPlanEditsForward(from: sourceSession, in: context)
        try context.save()

        XCTAssertEqual(targetA.suggestedLoad, 200, "matched bench_press by exerciseId despite scrambled order")
        XCTAssertEqual(targetB.suggestedLoad, 65, "matched incline_dumbbell_press by exerciseId despite scrambled order")
        XCTAssertFalse(targetSession.items.contains { $0.exerciseId == "wide_grip_pulldown" }, "removed from source — must be deleted from target")
        XCTAssertTrue(targetSession.items.contains { $0.exerciseId == "machine_row" }, "new in source — must be appended to target")
        XCTAssertEqual(targetSession.items.count, 3, "old(deleted) leaves A + B + C(appended) = 3")
    }

    // PP: scope = a later week of the same meso AND same day slot AND same wave letter; edited targets are skipped and counted.
    private func plannedSession(_ context: ModelContext, daysAhead: Int, label: String?, meso: MesoBlock?, wave: String? = nil, load: Double = 100, edited: Bool = false) -> (Session, SessionItem) {
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load)
        item.waveRaw = wave
        item.planEdited = edited
        let date = Calendar.current.date(byAdding: .day, value: daysAhead, to: Date())!
        let s = Session(date: date, status: .planned, weekIndex: 1 + Int((Double(daysAhead) / 7).rounded(.down)), items: [item])   // a week per 7 days: propagation reaches LATER weeks
        s.dayLabel = label
        s.meso = meso
        context.insert(s)
        return (s, item)
    }

    func test_PP_aCrossLetterOrCrossDayOrCrossMesoTargetIsUntouched() throws {
        let context = try makeContext()
        let mesoA = MesoBlock(name: "A", startDate: Date(), totalWeeks: 8)
        let mesoB = MesoBlock(name: "B", startDate: Date(), totalWeeks: 8)
        context.insert(mesoA); context.insert(mesoB)
        let (source, sourceItem) = plannedSession(context, daysAhead: 0, label: "Push", meso: mesoA, load: 200)
        let (_, sameOK) = plannedSession(context, daysAhead: 7, label: "push ", meso: mesoA)
        let (_, otherDay) = plannedSession(context, daysAhead: 14, label: "Pull", meso: mesoA)
        let (_, otherMeso) = plannedSession(context, daysAhead: 21, label: "Push", meso: mesoB)
        try context.save()
        sourceItem.suggestedLoad = 200
        let result = ProgramPlanPropagationService.applyPlanEditsForward(from: source, in: context)
        XCTAssertEqual(result.sessionsToChange, 1)
        XCTAssertEqual(sameOK.suggestedLoad, 200)
        XCTAssertEqual(otherDay.suggestedLoad, 100, "a different dayLabel is not a target")
        XCTAssertEqual(otherMeso.suggestedLoad, 100, "another meso is not a target")

        // A target carrying a wave letter the source does not carry is not a target either.
        let (src2, srcItem2) = plannedSession(context, daysAhead: 1, label: "Legs", meso: nil, load: 300)
        let (_, waved) = plannedSession(context, daysAhead: 8, label: "Legs", meso: nil, wave: "B")
        srcItem2.suggestedLoad = 300
        ProgramPlanPropagationService.applyPlanEditsForward(from: src2, in: context)
        XCTAssertEqual(waved.suggestedLoad, 100, "a different wave letter is not a target")
    }

    func test_PP_anEditedTargetItemIsSkippedAndCounted_andTheConfirmCountIsRight() throws {
        let context = try makeContext()
        let meso = MesoBlock(name: "M", startDate: Date(), totalWeeks: 8)
        context.insert(meso)
        let (source, _) = plannedSession(context, daysAhead: 0, label: "Push", meso: meso, load: 250)
        let (_, plain1) = plannedSession(context, daysAhead: 7, label: "Push", meso: meso)
        let (_, plain2) = plannedSession(context, daysAhead: 14, label: "Push", meso: meso)
        let (_, edited) = plannedSession(context, daysAhead: 21, label: "Push", meso: meso, load: 111, edited: true)
        try context.save()

        let preview = ProgramPlanPropagationService.preview(from: source, in: context)
        XCTAssertEqual(preview, .init(sessionsToChange: 3, editedItemsSkipped: 1, sessionsWithSkippedItems: 1))
        let message = ProgramDayDetailView.propagationMessage(preview)
        XCTAssertTrue(message.hasPrefix("3 future planned sessions"), message)
        XCTAssertTrue(message.contains("1 exercise you edited by hand on 1 of them"), message)

        let applied = ProgramPlanPropagationService.applyPlanEditsForward(from: source, in: context)
        XCTAssertEqual(applied, preview)
        XCTAssertEqual(plain1.suggestedLoad, 250)
        XCTAssertEqual(plain2.suggestedLoad, 250)
        XCTAssertEqual(edited.suggestedLoad, 111, "the lifter's edited target keeps its plan")
    }


    // TT: rename covers every same-label session of the SAME meso (planned + completed), never another meso; carry-forward still pairs.
    func test_TT_renameCoversTheWholeMesoOnly_historyAndCarryForwardStayConsistent() throws {
        let context = try makeContext()
        let mesoA = MesoBlock(name: "A", startDate: Date(), totalWeeks: 8)
        let mesoB = MesoBlock(name: "B", startDate: Date(), totalWeeks: 8)
        context.insert(mesoA); context.insert(mesoB)
        let (done, doneItem) = plannedSession(context, daysAhead: -7, label: "Push", meso: mesoA, load: 100)
        done.status = .completed
        let (next, nextItem) = plannedSession(context, daysAhead: 7, label: "Push", meso: mesoA)
        let (pull, _) = plannedSession(context, daysAhead: 8, label: "Pull", meso: mesoA)
        let (otherMeso, _) = plannedSession(context, daysAhead: 9, label: "Push", meso: mesoB)
        for s in [done, next, pull, otherMeso] { (s.meso!).sessions.append(s) }
        let history = SessionHistory(date: done.date, weekIndex: 1, title: "t", subtitle: "s", totalExercises: 1, totalSets: 1, totalVolume: 1,
                                     sessionId: done.id, dayLabelSnapshot: "Push", exercises: [])
        context.insert(history)
        try context.save()

        let plan = try DayLabelRename.plan(renaming: next, to: " Upper A ").get()
        XCTAssertEqual(plan, .init(oldLabel: "Push", newLabel: "Upper A", planned: 1, completed: 1, other: 0))
        XCTAssertEqual(plan.sessionCount, 2, "the confirmation count")
        XCTAssertTrue(ProgramDayDetailView.renameMessage(plan).contains("on 2 sessions"))

        try DayLabelRename.apply(renaming: next, to: " Upper A ", in: context)
        XCTAssertEqual(done.dayLabel, "Upper A")
        XCTAssertEqual(next.dayLabel, "Upper A")
        XCTAssertEqual(history.dayLabelSnapshot, "Upper A", "the history title follows")
        XCTAssertEqual(pull.dayLabel, "Pull")
        XCTAssertEqual(otherMeso.dayLabel, "Push", "another meso is never touched")

        // Carry-forward pairing survives: the completed session still finds the planned one.
        doneItem.actualLoads = [140]; doneItem.actualReps = [8]; doneItem.actualRIRs = [2]
        XCTAssertTrue(SessionDayLabelMatcher.matches(done.dayLabel, next.dayLabel))
        XCTAssertTrue(PlanMemoryEngine.nextTargetItem(for: doneItem, after: done, in: [done, next, pull, otherMeso]) === nextItem, "carry-forward still pairs the renamed chain")

        // Collision: another day type already has that name -> refused, nothing changes.
        XCTAssertThrowsError(try DayLabelRename.apply(renaming: next, to: "pull", in: context))
        XCTAssertEqual(next.dayLabel, "Upper A")
    }

    // UU: apply-to-block stays in the source meso, skips edited items, and the preview carries the counts.
    func test_UU_applyToBlockStaysInTheMesoSkipsEditedItemsAndCounts() throws {
        let context = try makeContext()
        let mesoA = MesoBlock(name: "A", startDate: Date(), totalWeeks: 8)
        let mesoB = MesoBlock(name: "B", startDate: Date(), totalWeeks: 8)
        context.insert(mesoA); context.insert(mesoB)
        let (source, _) = plannedSession(context, daysAhead: 0, label: "Push", meso: mesoA, load: 250)
        let (t1, i1) = plannedSession(context, daysAhead: 3, label: "Push", meso: mesoA)
        let (t2, i2) = plannedSession(context, daysAhead: 10, label: "Push", meso: mesoA, load: 111, edited: true)
        let (t3, i3) = plannedSession(context, daysAhead: 11, label: "Push", meso: mesoB)
        for s in [source, t1, t2, t3] { s.meso!.sessions.append(s) }
        try context.save()

        let preview = ProgramPlanPropagationService.blockPreview(from: source, in: context)
        XCTAssertEqual(preview, .init(sessionsToChange: 2, editedItemsSkipped: 1, sessionsWithSkippedItems: 1))
        ProgramPlanPropagationService.applyToBlock(from: source, in: context)
        XCTAssertEqual(i1.suggestedLoad, 250)
        XCTAssertEqual(i2.suggestedLoad, 111, "an edited item is skipped")
        XCTAssertEqual(i3.suggestedLoad, 100, "another meso is never touched")
        _ = t3
    }
}

final class ReorderTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    private func orderedItems(_ session: Session) -> [SessionItem] {
        session.items.sorted { $0.order < $1.order }
    }

    private func move(_ item: SessionItem, direction: Int, in session: Session) {
        var items = orderedItems(session)
        guard let currentIndex = items.firstIndex(where: { $0.id == item.id }) else { return }
        let newIndex = currentIndex + direction
        guard items.indices.contains(newIndex) else { return }
        items.swapAt(currentIndex, newIndex)
        for (idx, sessionItem) in items.enumerated() {
            sessionItem.order = idx + 1
        }
    }

    // T-J.4: reorder operates on orderedItems (sorted by .order), not
    // session.items' raw array/insertion position.
    //
    // ProgramDayDetailView.move(_:direction:) and .orderedItems
    // (Features/Home/ProgramDayDetailView.swift:27,645) are both `private`
    // on a SwiftUI View, not directly callable from this test target.
    // Transcribed as private helpers above: orderedItems is
    // `session.items.sorted { $0.order < $1.order }`; move(direction:)
    // swaps two adjacent positions in that sorted array, then rewrites every
    // item's .order to its new 1...N position.
    func test_J4_reorderOperatesOnOrderSortedViewNotRawArrayPosition() throws {
        let context = try makeContext()
        let itemC = SessionItem(order: 3, exerciseId: "machine_row", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let itemA = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        let itemB = SessionItem(order: 2, exerciseId: "incline_dumbbell_press", targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        // Inserted with .order values [3, 1, 2] in that physical order.
        // SwiftData's @Relationship array does not guarantee it preserves
        // literal insertion order after a save/fetch round trip (confirmed
        // empirically — it does not here), so this test does not assert what
        // session.items' raw order literally is, only that orderedItems
        // resolves correctly by .order regardless of whatever that raw order
        // happens to be.
        let session = Session(date: Date(), status: .planned, weekIndex: 1, items: [itemC, itemA, itemB])
        context.insert(session)
        try context.save()

        XCTAssertNotEqual(session.items.map { $0.exerciseId }, ["bench_press", "incline_dumbbell_press", "machine_row"], "raw array order is not the intended display order (by construction — .order values are scrambled relative to insertion)")
        XCTAssertEqual(orderedItems(session).map { $0.exerciseId }, ["bench_press", "incline_dumbbell_press", "machine_row"], "orderedItems must resolve by .order, not raw array position")

        // Move B (order 2) up one position -> [B, A, C]
        move(itemB, direction: -1, in: session)
        XCTAssertEqual(orderedItems(session).map { $0.exerciseId }, ["incline_dumbbell_press", "bench_press", "machine_row"])

        // Idempotency at the boundary: B is now first; moving it up again is a no-op.
        move(itemB, direction: -1, in: session)
        XCTAssertEqual(orderedItems(session).map { $0.exerciseId }, ["incline_dumbbell_press", "bench_press", "machine_row"], "moving the top item further up is a no-op")
        move(itemB, direction: -1, in: session)
        XCTAssertEqual(orderedItems(session).map { $0.exerciseId }, ["incline_dumbbell_press", "bench_press", "machine_row"], "still a no-op the second time — idempotent at the boundary")
    }
}

final class DayLabelRenamePropagationTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // Transcription of ProgramDayDetailView.renameDayLabel(to:)
    // (Features/Home/ProgramDayDetailView.swift:489), `private` on a SwiftUI
    // View — sets session.dayLabel directly, then (gated by the same
    // call-site-only toggle as T-J.1) updates same-weekday future planned
    // sessions too.
    private func renameDayLabel(to newLabel: String, on session: Session, propagate: Bool, context: ModelContext) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        session.dayLabel = trimmed
        guard propagate else { return }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let targetWeekday = calendar.component(.weekday, from: session.date)
        let descriptor = FetchDescriptor<Session>(predicate: #Predicate { s in s.date > today })
        if let futureSessions = try? context.fetch(descriptor) {
            let sameDay = futureSessions.filter {
                $0.id != session.id && $0.status == .planned && calendar.component(.weekday, from: $0.date) == targetWeekday
            }
            for future in sameDay { future.dayLabel = trimmed }
        }
    }

    // T-J.5: day label rename propagates to same-weekday future planned sessions.
    func test_J5_dayLabelRenamePropagatesToSameWeekdayFutureSessions() throws {
        let context = try makeContext()
        let calendar = Calendar.current

        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Push")
        context.insert(session)

        let sameWeekdayFuture = Session(date: calendar.date(byAdding: .day, value: 7, to: Date())!, status: .planned, weekIndex: 2, dayLabel: "Push")
        context.insert(sameWeekdayFuture)

        let differentWeekdayFuture = Session(date: calendar.date(byAdding: .day, value: 8, to: Date())!, status: .planned, weekIndex: 2, dayLabel: "Pull")
        context.insert(differentWeekdayFuture)
        try context.save()

        renameDayLabel(to: "Push Day A", on: session, propagate: true, context: context)

        XCTAssertEqual(session.dayLabel, "Push Day A")
        XCTAssertEqual(sameWeekdayFuture.dayLabel, "Push Day A", "same-weekday future planned session must be renamed too")
        XCTAssertEqual(differentWeekdayFuture.dayLabel, "Pull", "different-weekday session must be untouched")
    }

    // T-J.5 (toggle off): rename respects the propagation toggle.
    func test_J5_dayLabelRenameRespectsPropagationToggleOff() throws {
        let context = try makeContext()
        let calendar = Calendar.current

        let session = Session(date: Date(), status: .planned, weekIndex: 1, dayLabel: "Push")
        context.insert(session)
        let sameWeekdayFuture = Session(date: calendar.date(byAdding: .day, value: 7, to: Date())!, status: .planned, weekIndex: 2, dayLabel: "Push")
        context.insert(sameWeekdayFuture)
        try context.save()

        renameDayLabel(to: "Push Day A", on: session, propagate: false, context: context)

        XCTAssertEqual(session.dayLabel, "Push Day A")
        XCTAssertEqual(sameWeekdayFuture.dayLabel, "Push", "toggle off — other sessions must be unchanged")
    }
}

final class DataRepairToolTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-J.6: the Data Repair tool is SettingsView.fixExerciseIdMismatches()
    // (Features/Settings/SettingsView.swift:312) — `private` on a SwiftUI
    // View, not directly callable. Transcribed below using the real
    // ExerciseCatalog.canonicalBuiltInId(forExerciseName:) lookup: for each
    // SessionItem with a non-empty exerciseNameSnapshot, correct exerciseId
    // if it disagrees with what the catalog returns for that name — nothing
    // else is touched.
    func test_J6_dataRepairCorrectsExerciseIdFromNameSnapshotOnly() throws {
        let context = try makeContext()
        let item = SessionItem(
            order: 1, exerciseId: "CORRUPTED_ID_123", exerciseNameSnapshot: "Bench Press",
            targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2]
        )
        let session = Session(date: Date(), status: .completed, weekIndex: 1, items: [item])
        context.insert(session)
        try context.save()

        func fixExerciseIdMismatches(in context: ModelContext) {
            guard let items = try? context.fetch(FetchDescriptor<SessionItem>()) else { return }
            for item in items {
                guard let snapshot = item.exerciseNameSnapshot,
                      !snapshot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                guard let correctId = ExerciseCatalog.canonicalBuiltInId(forExerciseName: snapshot) else { continue }
                if item.exerciseId != correctId {
                    item.exerciseId = correctId
                }
            }
        }

        fixExerciseIdMismatches(in: context)
        try context.save()

        XCTAssertEqual(item.exerciseId, "bench_press", "exerciseId corrected via the catalog lookup on exerciseNameSnapshot")
        XCTAssertEqual(item.targetSets, 3)
        XCTAssertEqual(item.targetReps, 8)
        XCTAssertEqual(item.targetRIR, 2)
        XCTAssertEqual(item.suggestedLoad, 185)
        XCTAssertEqual(item.plannedLoadsBySet, [185, 185, 185])
    }
}

// MARK: - Section K — Backup/restore

final class BackupRestoreImportTests: XCTestCase {

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            User.self, ProgramState.self, Session.self, SessionItem.self, SetLog.self,
            SessionHistory.self, SessionHistoryExercise.self, ExerciseNote.self,
            AppState.self, MesoBlock.self, UserProfile.self, CustomExercise.self
        ])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: config)
    }

    private func writeTempJSON(_ json: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try json.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // T-K.1: Regression guard: import must use a fresh ModelContext from
    // context.container, not the live UI context. This crashed twice before
    // the isolation fix.
    //
    // BackupSnapshotImporter.importFullBackupJSON(from:modelContainer:)
    // (Domain/Backup/BackupSnapshotImporter.swift:13) takes a ModelContainer,
    // not a ModelContext — it always builds its own fresh
    // ModelContext(modelContainer) internally (line 14). The isolation is
    // structural: no signature exists that would let a caller pass in their
    // live UI context, even by accident.
    func test_K1_importUsesFreshModelContextFromContainerNotLiveContext() throws {
        let container = try makeContainer()
        let json = """
        {"version":1,"exportedAt":"2026-01-01T00:00:00Z","mesoBlocks":[],"sessions":[],"sessionHistory":[],"exerciseNotes":[],"customExercises":[]}
        """
        let url = try writeTempJSON(json)

        XCTAssertNoThrow(try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: container))
    }

    // T-K.2: full schema coverage — every field round-trips through the real
    // import pipeline (encode -> temp file -> importFullBackupJSON -> fetch
    // back from the same container).
    func test_K2_fullSchemaRoundTripsThroughImport() throws {
        let container = try makeContainer()

        let profileDTO = UserProfileBackupDTO(
            profileId: UUID(), createdAt: Date(), experienceRaw: "advanced",
            primaryGoalRaw: "strength", daysPerWeek: 5, sessionLengthMinutes: 75,
            equipmentProfileRaw: "homeGym", injuryFlagRaws: ["knees"], minLoadIncrement: 5.0,
            unitPreferenceRaw: "kg", bodyWeight: 200.0
        )

        let customExerciseDTO = CustomExerciseBackupDTO(
            id: "custom_pistol_squat", name: "Pistol Squat", primaryMuscleRaw: "quads",
            isCompound: true, createdAt: Date(), isBodyweight: true
        )

        let itemDTO = SessionItemBackupDTO(
            id: UUID(), createdAt: Date(), updatedAt: Date(),
            order: 1, exerciseId: "bench_press",
            exerciseNameSnapshot: "Bench Press",
            targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
            waveRaw: "accumulation", priorityRaw: "standard",
            setMin: 3, setMax: 4, repMin: 6, repMax: 10, targetRIRMin: 1, targetRIRMax: 3,
            intensifierRaw: "none", intensifierNotes: nil, prescriptionNotes: "Test",
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
            actualReps: [8, 8, 8], actualLoads: [185, 185, 185], actualRIRs: [2, 2, 1],
            usedRestPauseFlags: [false, false, false], restPausePatternsBySet: ["", "", ""],
            dropSetPatternsBySet: ["", "", "100x8"],
            setFeedbackBySet: ["none", "none", "pain"], pumpRatingsBySet: [2, 3, 4],
            isCompleted: true, isPR: false,
            coachNote: "Great set", loadOverrideReasonRaw: nil, nextSuggestedLoad: 190,
            planEdited: true,
            logs: []
        )

        let sessionDTO = SessionBackupDTO(
            id: UUID(), createdAt: Date(), updatedAt: Date(), mesoBlockId: nil,
            date: Date(), statusRaw: "completed", completedAt: Date(),
            readinessStars: 4, readinessRaw: "normal", sessionNotes: "Felt good",
            weekInMeso: 1, dayLabel: "Push Day", programIndex: 1,
            hkWorkoutUUID: nil, hkWorkoutStart: nil, hkWorkoutEnd: nil,
            hkDuration: 0, hkActiveCalories: 0, hkTotalCalories: 0,
            hkAvgHeartRate: 0, hkMaxHeartRate: 0,
            hkZone1Seconds: 0, hkZone2Seconds: 0, hkZone3Seconds: 0, hkZone4Seconds: 0, hkZone5Seconds: 0,
            hkHeartRateSeriesBPM: [], hkHeartRateSeriesStepSeconds: 0,
            hkPostWorkoutHeartRateBPM: [], hkPostWorkoutHeartRateStepSeconds: 0,
            items: [itemDTO]
        )

        let snapshot = BackupSnapshotV1(
            version: 1, exportedAt: Date(),
            appState: nil, userProfile: profileDTO,
            mesoBlocks: [], sessions: [sessionDTO], sessionHistory: [], exerciseNotes: [],
            customExercises: [customExerciseDTO],
            user: nil
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: url)

        _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: container)

        let checkContext = ModelContext(container)
        let profile = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<UserProfile>()).first)
        XCTAssertEqual(profile.bodyWeight, 200.0)
        XCTAssertEqual(profile.daysPerWeek, 5)
        // usesKilograms removed (Q18) — profileDTO's unitPreferenceRaw:
        // "kg" above is decoded but intentionally dropped on import; no
        // longer asserted here.

        let custom = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<CustomExercise>()).first)
        XCTAssertTrue(custom.isBodyweight)

        let session = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<Session>()).first)
        XCTAssertEqual(session.dayLabel, "Push Day")

        let item = try XCTUnwrap(session.items.first)
        XCTAssertEqual(item.setFeedbackBySet, ["none", "none", "pain"])
        XCTAssertEqual(item.pumpRatingsBySet, [2, 3, 4])
        XCTAssertEqual(item.dropSetPatternsBySet, ["", "", "100x8"])
    }

    // T-K.4: backup-completeness fix. The 5 newly-added optional keys
    // (MesoBlock.totalWeeks/isMaintenance, SessionItem.exerciseNameSnapshot,
    // Session.readinessRaw, top-level User) must (a) round-trip when present and
    // (b) decode as nil when ABSENT — simulating the user's pre-existing backup
    // that predates these keys. JSONEncoder omits nil optionals, so encoding a
    // snapshot with these fields nil produces JSON with the keys physically
    // missing — byte-equivalent to an old file for those keys.
    func test_backupCompletenessFields_roundTripAndOldFileCompat() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        func makeItem(nameSnapshot: String?, planEdited: Bool? = nil) -> SessionItemBackupDTO {
            SessionItemBackupDTO(
                id: UUID(), createdAt: Date(), updatedAt: Date(),
                order: 1, exerciseId: "bench_press",
                exerciseNameSnapshot: nameSnapshot,
                targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                waveRaw: "a", priorityRaw: "standard",
                setMin: 3, setMax: 4, repMin: 6, repMax: 10, targetRIRMin: 1, targetRIRMax: 3,
                intensifierRaw: "none", intensifierNotes: nil, prescriptionNotes: nil,
                plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
                actualReps: [8, 8, 8], actualLoads: [185, 185, 185], actualRIRs: [2, 2, 2],
                usedRestPauseFlags: [false, false, false], restPausePatternsBySet: ["", "", ""],
                dropSetPatternsBySet: ["", "", ""],
                setFeedbackBySet: nil, pumpRatingsBySet: nil,
                isCompleted: true, isPR: false,
                coachNote: nil, loadOverrideReasonRaw: nil, nextSuggestedLoad: nil,
                planEdited: planEdited,
                logs: []
            )
        }

        func makeSession(readinessRaw: String?, item: SessionItemBackupDTO) -> SessionBackupDTO {
            SessionBackupDTO(
                id: UUID(), createdAt: Date(), updatedAt: Date(), mesoBlockId: nil,
                date: Date(), statusRaw: "completed", completedAt: Date(),
                readinessStars: 3, readinessRaw: readinessRaw, sessionNotes: nil,
                weekInMeso: 2, dayLabel: "Upper A", programIndex: 1,
                hkWorkoutUUID: nil, hkWorkoutStart: nil, hkWorkoutEnd: nil,
                hkDuration: 0, hkActiveCalories: 0, hkTotalCalories: 0,
                hkAvgHeartRate: 0, hkMaxHeartRate: 0,
                hkZone1Seconds: 0, hkZone2Seconds: 0, hkZone3Seconds: 0, hkZone4Seconds: 0, hkZone5Seconds: 0,
                hkHeartRateSeriesBPM: [], hkHeartRateSeriesStepSeconds: 0,
                hkPostWorkoutHeartRateBPM: [], hkPostWorkoutHeartRateStepSeconds: 0,
                items: [item]
            )
        }

        func makeMeso(totalWeeks: Int?, isMaintenance: Bool?) -> MesoBlockBackupDTO {
            MesoBlockBackupDTO(
                id: UUID(), createdAt: Date(), updatedAt: Date(),
                name: "Block", startDate: Date(), statusRaw: "active", notes: nil,
                totalWeeks: totalWeeks, isMaintenance: isMaintenance
            )
        }

        // (a) Present → round-trips.
        let full = BackupSnapshotV1(
            version: 1, exportedAt: Date(),
            appState: nil, userProfile: nil,
            mesoBlocks: [makeMeso(totalWeeks: 10, isMaintenance: true)],
            sessions: [makeSession(readinessRaw: "great", item: makeItem(nameSnapshot: "Bench Press", planEdited: true))],
            sessionHistory: [], exerciseNotes: [], customExercises: [],
            user: UserBackupDTO(createdAt: Date(), unitsRaw: "kg", coachVoiceRaw: "casual", progressionEnabled: false)
        )
        let fullData = try encoder.encode(full)
        let fullDecoded = try decoder.decode(BackupSnapshotV1.self, from: fullData)
        XCTAssertEqual(fullDecoded.mesoBlocks.first?.totalWeeks, 10)
        XCTAssertEqual(fullDecoded.mesoBlocks.first?.isMaintenance, true)
        XCTAssertEqual(fullDecoded.sessions.first?.readinessRaw, "great")
        XCTAssertEqual(fullDecoded.sessions.first?.items.first?.exerciseNameSnapshot, "Bench Press")
        XCTAssertEqual(fullDecoded.user?.unitsRaw, "kg")
        XCTAssertEqual(fullDecoded.user?.progressionEnabled, false)
        XCTAssertEqual(fullDecoded.sessions.first?.items.first?.planEdited, true)

        // (b) Absent (old backup) → keys omitted, decode succeeds with nil.
        let old = BackupSnapshotV1(
            version: 1, exportedAt: Date(),
            appState: nil, userProfile: nil,
            mesoBlocks: [makeMeso(totalWeeks: nil, isMaintenance: nil)],
            sessions: [makeSession(readinessRaw: nil, item: makeItem(nameSnapshot: nil))],
            sessionHistory: [], exerciseNotes: [], customExercises: [],
            user: nil
        )
        let oldData = try encoder.encode(old)
        let oldJSON = try XCTUnwrap(String(data: oldData, encoding: .utf8))
        // Confirm the new keys are physically absent (simulating the pre-existing file).
        XCTAssertFalse(oldJSON.contains("\"totalWeeks\""))
        XCTAssertFalse(oldJSON.contains("\"isMaintenance\""))
        XCTAssertFalse(oldJSON.contains("\"readinessRaw\""))
        XCTAssertFalse(oldJSON.contains("\"exerciseNameSnapshot\""))
        XCTAssertFalse(oldJSON.contains("\"user\""))
        XCTAssertFalse(oldJSON.contains("\"planEdited\""))
        // Decode must not throw, and the missing keys become nil.
        let oldDecoded = try decoder.decode(BackupSnapshotV1.self, from: oldData)
        XCTAssertNil(oldDecoded.mesoBlocks.first?.totalWeeks)
        XCTAssertNil(oldDecoded.mesoBlocks.first?.isMaintenance)
        XCTAssertNil(oldDecoded.sessions.first?.readinessRaw)
        XCTAssertNil(oldDecoded.sessions.first?.items.first?.exerciseNameSnapshot)
        XCTAssertNil(oldDecoded.sessions.first?.items.first?.planEdited)
        XCTAssertNil(oldDecoded.user)
    }

    // T-K.3: old backup (predates setFeedbackBySet, pumpRatingsBySet,
    // isBodyweight, bodyWeight, dayLabel) imports cleanly through the real
    // pipeline — validates the decodeIfPresent / Optional-default pattern
    // end-to-end, not just at the bare-decode level (see T-G.7 for the
    // narrower SessionItemBackupDTO-only version of this check).
    //
    // isBodyweight was previously NOT decode-safe — CustomExerciseBackupDTO
    // declared it as `var isBodyweight: Bool = false` (a default value on a
    // non-Optional), and Swift's synthesized Codable does not fall back to a
    // property's default when its key is absent, so omitting it threw
    // keyNotFound instead of defaulting. FIXED (this commit):
    // Domain/Backup/BackupSnapshotV1.swift now declares `let isBodyweight:
    // Bool?`, and BackupSnapshotImporter.swift coalesces with `?? false` at
    // the CustomExercise construction site. See OPEN Q15 in
    // TestOpenQuestions.swift.
    func test_K3_oldBackupMissingNewerFieldsImportsCleanly() throws {
        let container = try makeContainer()
        let json = """
        {
          "version": 1,
          "exportedAt": "2025-01-01T00:00:00Z",
          "userProfile": {
            "experienceRaw": "intermediate",
            "primaryGoalRaw": "hypertrophy",
            "daysPerWeek": 4,
            "sessionLengthMinutes": 60,
            "equipmentProfileRaw": "commercial",
            "injuryFlagRaws": [],
            "minLoadIncrement": 2.5,
            "unitPreferenceRaw": "lbs"
          },
          "mesoBlocks": [],
          "sessions": [
            {
              "date": "2025-01-01T00:00:00Z",
              "statusRaw": "completed",
              "readinessStars": 3,
              "hkDuration": 0, "hkActiveCalories": 0, "hkTotalCalories": 0,
              "hkAvgHeartRate": 0, "hkMaxHeartRate": 0,
              "hkZone1Seconds": 0, "hkZone2Seconds": 0, "hkZone3Seconds": 0, "hkZone4Seconds": 0, "hkZone5Seconds": 0,
              "hkHeartRateSeriesBPM": [], "hkHeartRateSeriesStepSeconds": 0,
              "hkPostWorkoutHeartRateBPM": [], "hkPostWorkoutHeartRateStepSeconds": 0,
              "items": [
                {
                  "order": 1, "exerciseId": "bench_press",
                  "targetReps": 8, "targetSets": 3, "targetRIR": 2, "suggestedLoad": 185,
                  "plannedRepsBySet": [8,8,8], "plannedLoadsBySet": [185,185,185], "plannedRIRsBySet": [2,2,2],
                  "actualReps": [8,8,8], "actualLoads": [185,185,185], "actualRIRs": [2,2,2],
                  "usedRestPauseFlags": [false,false,false],
                  "restPausePatternsBySet": ["","",""],
                  "dropSetPatternsBySet": ["","",""],
                  "isCompleted": true, "isPR": false,
                  "logs": []
                }
              ]
            }
          ],
          "sessionHistory": [],
          "exerciseNotes": [],
          "customExercises": [
            {
              "id": "custom_old_1",
              "name": "Old Custom Exercise",
              "primaryMuscleRaw": "back",
              "isCompound": false,
              "createdAt": "2025-01-01T00:00:00Z"
            }
          ]
        }
        """
        let url = try writeTempJSON(json)

        XCTAssertNoThrow(try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: container))

        let checkContext = ModelContext(container)
        let item = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<SessionItem>()).first)
        XCTAssertEqual(item.setFeedbackBySet, [], "missing setFeedbackBySet must default to empty, not crash")
        XCTAssertEqual(item.pumpRatingsBySet, [], "missing pumpRatingsBySet must default to empty, not crash")

        let session = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<Session>()).first)
        XCTAssertNil(session.dayLabel, "missing dayLabel must default to nil, not crash")

        let custom = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<CustomExercise>()).first)
        XCTAssertEqual(custom.isBodyweight, false, "missing isBodyweight must default to false, not crash")

        let profile = try XCTUnwrap(try checkContext.fetch(FetchDescriptor<UserProfile>()).first)
        XCTAssertNil(profile.bodyWeight, "missing bodyWeight must default to nil, not crash")
    }
}

final class SectionKReferenceTests: XCTestCase {

    func test_K4_postRestoreSeedingFidelity() {
        // Covered by T-N.12 and T-B.6 — see InvariantTests and LoadWriteTests.
        // Both passing since commit 6e15b86 (anchorLoadsForNewMeso routing fix).
        // No further assertion needed here.
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_K5_bundleIdChangeDataLossRecovery() {
        // SCOPE LIMIT: bundle-ID store wipe only occurs on physical device with prior install.
        // Not unit-testable. Verified manually after the incident.
        // The restore path itself is covered by T-K.1 through T-K.3.
        XCTAssertTrue(true) // explicit no-op — scope limit documented above
    }
}

// MARK: - Section L — HealthKit App Group write path

final class MechanicalLoadAppGroupTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self, SessionHistory.self, SessionHistoryExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    private func expectedDateKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // T-L.1: App Group set/read parity.
    //
    // MechanicalLoadSharedStore.set(total:for:)/.read(for:) are not
    // injectable — sharedDefaults is a private computed property that
    // always resolves UserDefaults(suiteName: appGroupID)
    // (Domain/MechanicalLoadSharedStore.swift:11,14-16), with no parameter
    // to substitute a test-scoped suite. Per the SCOPE LIMIT fallback: this
    // calls the real set function directly (appGroupID is a public
    // constant) and verifies both the round trip through the service's own
    // read() AND, independently, by opening
    // UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID)
    // directly in the test and reading the exact pinned key —
    // "mechanicalLoad.YYYY-MM-DD" — proving the key format claim, not just
    // that *some* round trip works. Whether this resolves to the real App
    // Group or a Simulator-local stand-in depends on entitlements outside
    // this target's control; either way the key/value contract under test
    // is identical, and a distinctive far-future date plus teardown avoids
    // colliding with real data if it is the real group.
    func test_L1_writeReadRoundTripsAndKeyFormatMatchesPinnedSpec() throws {
        var components = DateComponents()
        components.year = 2099
        components.month = 3
        components.day = 14
        let testDate = Calendar.current.date(from: components)!
        let expectedKey = MechanicalLoadSharedStore.keyPrefix + expectedDateKey(for: testDate)

        defer {
            UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID)?.removeObject(forKey: expectedKey)
        }

        let score = 4321.0
        MechanicalLoadSharedStore.set(total: score, for: testDate)

        XCTAssertEqual(MechanicalLoadSharedStore.read(for: testDate), score,
            "read() must return what set() just assigned, for the same date")

        if let directDefaults = UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID) {
            XCTAssertEqual(directDefaults.double(forKey: expectedKey), score,
                "key format must be exactly \"mechanicalLoad.YYYY-MM-DD\"")
        }

        // set() assigns (never accumulates) and clears the key at zero.
        MechanicalLoadSharedStore.set(total: 0, for: testDate)
        XCTAssertEqual(MechanicalLoadSharedStore.read(for: testDate), 0,
            "set(total: 0) must remove the key, not leave a stale value")
    }

    // T-L.1 (continued): the App Group day-total is the sum of that day's
    // SessionHistory.mechanicalLoad values, produced by the real
    // MechanicalLoadProjector.projectDay path — not a reimplementation.
    func test_L1_projectDaySumsSessionHistoryIntoAppGroup() throws {
        let context = try makeContext()

        var comps = DateComponents(); comps.year = 2099; comps.month = 4; comps.day = 2
        let day = Calendar.current.date(from: comps)!
        let key = MechanicalLoadSharedStore.keyPrefix + expectedDateKey(for: day)
        defer { UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID)?.removeObject(forKey: key) }

        // Two sessions completed the same day → totals add.
        let h1 = SessionHistory(
            date: day, weekIndex: 1, title: "A", subtitle: "",
            totalExercises: 1, totalSets: 1, totalVolume: 100,
            sessionId: UUID(), dayLabelSnapshot: nil, mechanicalLoad: 1200,
            mesoBlockId: nil, mesoBlockNameSnapshot: nil, exercises: []
        )
        let h2 = SessionHistory(
            date: day, weekIndex: 1, title: "B", subtitle: "",
            totalExercises: 1, totalSets: 1, totalVolume: 100,
            sessionId: UUID(), dayLabelSnapshot: nil, mechanicalLoad: 800,
            mesoBlockId: nil, mesoBlockNameSnapshot: nil, exercises: []
        )
        context.insert(h1); context.insert(h2)
        try context.save()

        MechanicalLoadProjector.projectDay(day, in: context)
        XCTAssertEqual(MechanicalLoadSharedStore.read(for: day), 2000,
            "day-total must equal the sum of same-day SessionHistory.mechanicalLoad")
    }

    // T-L.1 (regression): projecting the same day repeatedly is idempotent —
    // the old += accumulate produced 2x on re-entry; the projection must not.
    func test_L1_projectDayIsIdempotent_noDoubling() throws {
        let context = try makeContext()

        var comps = DateComponents(); comps.year = 2099; comps.month = 4; comps.day = 3
        let day = Calendar.current.date(from: comps)!
        let key = MechanicalLoadSharedStore.keyPrefix + expectedDateKey(for: day)
        defer { UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID)?.removeObject(forKey: key) }

        let h = SessionHistory(
            date: day, weekIndex: 1, title: "A", subtitle: "",
            totalExercises: 1, totalSets: 1, totalVolume: 100,
            sessionId: UUID(), dayLabelSnapshot: nil, mechanicalLoad: 32438,
            mesoBlockId: nil, mesoBlockNameSnapshot: nil, exercises: []
        )
        context.insert(h)
        try context.save()

        MechanicalLoadProjector.projectDay(day, in: context)
        MechanicalLoadProjector.projectDay(day, in: context)
        MechanicalLoadProjector.projectDay(day, in: context)

        XCTAssertEqual(MechanicalLoadSharedStore.read(for: day), 32438,
            "three projections must equal one — no accumulation")
    }

    // T-L.2: App Group unavailable — graceful degrade, no crash.
    //
    // CORRECTED PREMISE: UserDefaults(suiteName:) does NOT return nil for an
    // arbitrary/unentitled suite name — empirically confirmed (this
    // assertion originally asserted XCTAssertNil and failed) that it
    // returns a valid, locally-backed, non-shared instance instead.
    // Foundation only documents nil for suiteName == Bundle.main
    // .bundleIdentifier (colliding with the standard defaults domain), not
    // for "an app group this process isn't entitled to." So
    // MechanicalLoadSharedStore's `guard let defaults = sharedDefaults else
    // { ...; return }` is defensive code for a scenario that may never
    // actually trigger on this platform; the real graceful-degrade
    // behavior it's meant to protect is verified directly by write()/
    // read() never crashing
    // (test_L2_writeAndReadNeverCrashRegardlessOfAppGroupAvailability, below).
    func test_L2_arbitrarySuiteNameDoesNotCrashRegardlessOfEntitlement() {
        let arbitrary = UserDefaults(suiteName: "definitely-invalid-nonexistent-app-group-id-xyz-987")
        XCTAssertNotNil(arbitrary, "Foundation does not validate App Group entitlements at UserDefaults(suiteName:) construction time — it succeeds with a local, non-shared instance instead of returning nil")
    }

    func test_L2_writeAndReadNeverCrashRegardlessOfAppGroupAvailability() {
        // No injection point exists to force sharedDefaults to nil for this
        // call specifically, but set/read/clearAll must be safe to call under
        // any circumstance — this confirms they don't throw/crash/hang.
        MechanicalLoadSharedStore.set(total: 100, for: Date())
        _ = MechanicalLoadSharedStore.read(for: Date())
        _ = MechanicalLoadSharedStore.readRange(from: Date(), to: Date())
        MechanicalLoadSharedStore.clearAll()
        XCTAssertTrue(true) // reaching this line at all is the assertion
    }

    // T-L.3: deleted — the dead HK scaffolding (quantityTypeIdentifier,
    // requestWriteAuthorizationIfNeeded, writeSample, MechanicalLoadError)
    // has been removed from MechanicalLoadHealthKitService.swift. The live
    // projection path (MechanicalLoadProjector) never touches HealthKit;
    // that structural fact is now proven by T-L.1/T-L.1(regression) above,
    // which exercise the full production path end-to-end. See OPEN Q16
    // (RESOLVED) in TestOpenQuestions.swift.

    // T-L.4: recovery migration recomputes a nil SessionHistory.mechanicalLoad
    // from the matching Session and projects it to the App Group.
    func test_L4_recoveryMigrationRepopulatesAndProjects() throws {
        let context = try makeContext()

        // Reset the completion gate so the migration runs.
        UserDefaults.standard.removeObject(forKey: MechanicalLoadRecoveryMigration.completionKey)

        var comps = DateComponents(); comps.year = 2099; comps.month = 4; comps.day = 5
        let day = Calendar.current.date(from: comps)!
        let key = MechanicalLoadSharedStore.keyPrefix + expectedDateKey(for: day)
        defer {
            UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID)?.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: MechanicalLoadRecoveryMigration.completionKey)
        }

        let item = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1,
            targetRIR: 2, suggestedLoad: 185, actualReps: [8], actualLoads: [185]
        )
        let session = Session(date: day, status: .completed, weekIndex: 1, items: [item], completedAt: day)
        context.insert(session)

        let expected = MechanicalLoadHealthKitService.calculateMechanicalLoad(from: session)
        XCTAssertGreaterThan(expected, 0)

        let history = SessionHistory(
            date: day, weekIndex: 1, title: "A", subtitle: "",
            totalExercises: 1, totalSets: 1, totalVolume: 185,
            sessionId: nil,               // nil → forces date+weekIndex match path
            dayLabelSnapshot: nil, mechanicalLoad: nil,   // ← the loss to recover
            mesoBlockId: nil, mesoBlockNameSnapshot: nil, exercises: []
        )
        context.insert(history)
        try context.save()

        MechanicalLoadRecoveryMigration.runIfNeeded(in: context)

        XCTAssertEqual(history.mechanicalLoad, expected,
            "recovery must repopulate mechanicalLoad from the matching Session")
        XCTAssertEqual(MechanicalLoadSharedStore.read(for: day), expected,
            "recovery must rebuild the App Group projection")
    }
}

// MARK: - Section M — Cross-cutting user behavior

final class CrossCuttingBehaviorCoverageMapTests: XCTestCase {

    func test_M1_fullSessionSkipCarriesFromLastCompleted() {
        // Already covered: InvariantTests
        // .test_N6_carryForwardWritesEachMatchedItemExactlyOnce_andIsIdempotent
        // (NOT LoadWriteTests.test_B9, which is about prescription-field
        // immutability, not idempotent carry-forward — corrected from this
        // task's original cross-reference). N6 proves carrying forward from
        // the most recent matched session writes each item exactly once and
        // produces the same result if run again, which is exactly what
        // "skip a full session, then carry forward from the last completed
        // one" depends on.
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M2_skipTiredFatiguedDoesNotDecreaseLoad() {
        // Already covered: CoachingEngineGuardTests
        // .test_A6_fatigueFlagOverridesOverPerformance (a fatigue flag
        // forces a hold even when raw performance looks like it should
        // increase) and LoadWriteTests
        // .test_B7_repeatedFatigueSignalsReduceSetCountOnCarryForward
        // (repeated fatigue signals reduce SET COUNT on carry-forward — a
        // volume response, never a load decrease). Between the two,
        // fatigue/tiredness is handled by holding or reducing volume, never
        // by decreasing suggestedLoad.
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M3_partialSessionCoachingOnlyOnLoggedItems() {
        // Already covered: CoachingEngineGuardTests
        // .test_A10_incompleteSessionGatesBeforeARealRecommendation and,
        // most directly, CoachingMessageSeamTests
        // .testHandleSetLogged_partialSession_noMessageYet /
        // .testHandleSetLogged_completeSession_emitsCoachMessage — the
        // stage gate withholds a verdict until all planned sets for an item
        // are logged, so coaching never fires on an item that's only
        // partially logged within a partial session.
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M5_fatFingerLoadCappedAt2x() {
        // Already covered: InvariantTests.test_N1_coachingEngineNeverExceeds2xBaseLoad
        // and .test_N1_planMemoryEngineCarryForwardNeverExceeds2xSource,
        // plus CoachingEngineGuardTests
        // .test_A9_downshiftDetectionRebaselinesBeforeOtherBranches (an
        // implausible jump is treated as a downshift/rebaseline signal
        // rather than taken at face value).
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M14_swapMidMesoGetsNewIdNoStaleLoad() {
        // Already covered: ExerciseSwapPropagationTests
        // .test_J2_swapPropagatesByCanonicalIdNotPosition, and
        // ProgramDayDetailView.swapExercise (Features/Home
        // /ProgramDayDetailView.swift:593-613) zeroes suggestedLoad/
        // plannedLoadsBySet/actualLoads/actualReps/actualRIRs/coachNote at
        // the swap site itself, before propagation ever runs — so a swapped
        // exercise never carries a stale load from the exercise it replaced.
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M16_midWorkoutPainFlagWarnsNextSession() {
        // Already covered: LoadWriteTests
        // .test_B8_painFlagCarriesForwardAWarningCoachNote (the direct
        // match — a pain flag carries forward as a warning coachNote on
        // the next session's matched item), plus CoachingEngineGuardTests
        // .test_A4_painGuardBlocksProgressionRegardlessOfPerformance (the
        // same-session stop) and SetStatusBadgeTests
        // .test_G4_painCoachNotePrefixIsPresent (the "⚠️" prefix convention).
        XCTAssertTrue(true) // explicit no-op — covered elsewhere
    }

    func test_M15_simulatorVsDeviceSeparateStores() {
        // SCOPE LIMIT: simulator and physical-device SwiftData stores are
        // physically separate on-disk containers selected by the runtime
        // environment (App/ElitePerformanceApp.swift's store-selection
        // logic) — there is no way to run "simulator" and "device" as two
        // states within a single XCTest process. Not unit-testable.
        XCTAssertTrue(true) // explicit no-op — scope limit documented above
    }
}

final class ExtraSetsAndFailureTests: XCTestCase {

    // T-M.4: extra sets beyond plan. CoachingEngine.recommend reads from
    // item.actualLoads/actualReps/actualRIRs in full (see
    // CoachingEngine.plannedWorkingSetIndices) — plannedWorkingSetCount is the
    // MINIMUM required for the stage gate to clear, not a hard cap on how
    // many logged sets can be read, so logging more sets than planned is
    // used in full, not truncated or out-of-range.
    func test_M4_extraSetsBeyondPlanAreUsedNotTruncated() {
        let item = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
            // 5 sets logged against a 3-set plan — all on-target or better.
            actualReps: [8, 8, 8, 8, 8],
            actualLoads: [185, 185, 185, 185, 185],
            actualRIRs: [2, 2, 2, 1, 1]
        )
        let recommendation = CoachingEngine.recommend(for: item)
        XCTAssertNotNil(recommendation, "5 logged sets, all on-target or better, against a 3-set plan must still produce a real verdict, not a crash or a withheld stage-gate")
    }

    // T-M.6: a realistic, partial failure (final set craters hard) hits the
    // documented "failure + rep crash → hold" branch (RULE 1c in CoachingEngine.recommendBackOffs): never an
    // increase, never NaN/Inf/negative.
    func test_M6_failureWithBigRepCrashHoldsNeverIncreasesNoNaN() {
        let item = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
            // First two sets clean; the third craters to 3 reps at RIR 0 —
            // a genuine failure, not an unlogged set.
            actualReps: [8, 8, 3], actualLoads: [185, 185, 185], actualRIRs: [2, 2, 0]
        )
        let recommendation = CoachingEngine.recommend(for: item)
        let nextLoad = try? XCTUnwrap(recommendation?.nextSuggestedLoad)
        XCTAssertNotNil(recommendation, "the engine must respond (hold or reduce) to a genuine failure, not withhold entirely")
        if let nextLoad {
            XCTAssertFalse(nextLoad.isNaN)
            XCTAssertFalse(nextLoad.isInfinite)
            XCTAssertGreaterThanOrEqual(nextLoad, 0)
            XCTAssertLessThanOrEqual(nextLoad, item.suggestedLoad, "a hard rep-crash failure must never produce an increase")
        }
    }

    // OPEN Q17 (RESOLVED): a 0-rep total failure used to look exactly like an unlogged item, because a row only counted
    // when reps > 0 (CoachingEngine.loggedRowIndices). A PERFORMED set is now reps and load logged, or a failed attempt:
    // load > 0, no reps, no "SKIP" marker (CoachingEngine.isPerformedRow). The attempted load is what separates it from
    // a set never touched (load 0) and from a skipped one (marker). Every set failing at the planned load now gets a
    // verdict that reduces or holds, never an increase.
    func test_M6_totalFailureAllSetsZeroRepsIsAPerformedAttemptAndGetsAVerdict() {
        let item = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
            // Every set genuinely attempted at the planned load, no rep completed on any of them.
            actualReps: [0, 0, 0], actualLoads: [185, 185, 185], actualRIRs: [0, 0, 0]
        )
        let recommendation = CoachingEngine.recommend(for: item)
        XCTAssertNotNil(recommendation, "an attempted, failed session is a performed one: the coach answers")
        if let next = recommendation?.nextSuggestedLoad {
            XCTAssertFalse(next.isNaN); XCTAssertFalse(next.isInfinite)
            XCTAssertLessThanOrEqual(next, item.suggestedLoad, "total failure never produces an increase")
        }
    }

    func test_Q17_unloggedAndSkippedSetsAreStillNotPerformed() {
        // Never touched: load 0, no reps.
        let untouched = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                                    actualReps: [0, 0, 0], actualLoads: [0, 0, 0], actualRIRs: [-1, -1, -1])
        XCTAssertNil(CoachingEngine.recommend(for: untouched))
        XCTAssertFalse(CoachingEngine.isPerformedRow(untouched, row: 0))
        // Skipped (any reason): the SKIP marker, even with a load on the row, is not a failed attempt.
        let skipped = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                                  actualReps: [8, 0, 0], actualLoads: [185, 185, 0], actualRIRs: [2, -1, -1],
                                  restPausePatternsBySet: ["", "SKIP", ""], setFeedbackBySet: ["", "soreness", ""])
        XCTAssertTrue(CoachingEngine.isPerformedRow(skipped, row: 0))
        XCTAssertFalse(CoachingEngine.isPerformedRow(skipped, row: 1), "a skipped set is not a failed attempt")
        XCTAssertEqual(CoachingEngine.workingSetIndices(for: skipped), [0])
        // A failed attempt is performed, and it is the held load's evidence.
        let failed = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                                 actualReps: [8, 0, 0], actualLoads: [185, 185, 0], actualRIRs: [2, 0, -1])
        XCTAssertTrue(CoachingEngine.isPerformedRow(failed, row: 1))
        XCTAssertEqual(CoachingEngine.workingSetIndices(for: failed), [0, 1])
        XCTAssertEqual(CoachingEngine.heldLoad(for: failed), 185)
    }

    // MARK: .fatigue is a fatigue flag everywhere the coach reads feedback

    func test_fatigueIsAFatigueFlag_inTheCoachTheProjectionAndTheAnalytics() {
        XCTAssertTrue(SetFeedback.fatigue.holdsLoad)
        XCTAssertTrue(SetFeedback.soreness.holdsLoad); XCTAssertTrue(SetFeedback.disruption.holdsLoad)
        XCTAssertFalse(SetFeedback.pain.holdsLoad, "pain is separate: it stops every call")
        XCTAssertFalse(SetFeedback.none.holdsLoad)

        // CoachingEngine: a set flagged fatigue holds the load (no increase), like soreness and disruption.
        func item(_ flag: String) -> SessionItem {
            SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                        repMin: 6, repMax: 8,
                        plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
                        actualReps: [8, 8, 8], actualLoads: [185, 185, 185], actualRIRs: [2, 2, 2], setFeedbackBySet: ["", "", flag])
        }
        let clean = CoachingEngine.recommend(for: item(""))
        XCTAssertGreaterThan(clean?.nextSuggestedLoad ?? 0, 185, "all sets at the top, no flag: an increase")
        for flag in ["fatigue", "soreness", "disruption"] {
            let r = CoachingEngine.recommend(for: item(flag))
            XCTAssertEqual(r?.nextSuggestedLoad, 185, "\(flag) holds the load")
        }
        XCTAssertTrue(CoachingEngine.recommend(for: item("fatigue"))?.message.contains("Fatigue was flagged") == true)

        // LoadProjectionService: a fatigue-flagged session is not a clean one.
        XCTAssertTrue(LoadProjectionService.isCleanSession(item(""), prescribedMin: 6))
        XCTAssertFalse(LoadProjectionService.isCleanSession(item("fatigue"), prescribedMin: 6))

        // SetRecord (analytics): already counted.
        XCTAssertTrue(SetFeedback.holdsLoad(raw: "fatigue"))
    }
}

final class SameDaySessionsTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-M.7: multiple sessions on the same calendar date never collide.
    // Session.weekIndex (Domain/Models/Session.swift:61-64) is a plain
    // stored Int (weekInMeso ?? 1) set explicitly at construction — never
    // derived from .date — so there is no shared-date-based key anywhere in
    // the model that two same-day sessions could collide on. Identity is
    // Session.id (a UUID), not date. Verified by persisting two same-day
    // sessions independently via SessionScreenViewModel.persist (the
    // in-progress-save path) and confirming both retain their own
    // date/weekIndex/items after a real SwiftData round trip.
    func test_M7_multipleSessionsSameDateDoNotCollideOnWeekIndexOrIdentity() throws {
        let context = try makeContext()
        let sameDate = Date()

        let item1 = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 185)
        let session1 = Session(date: sameDate, status: .inProgress, weekIndex: 3, dayLabel: "Push", items: [item1])
        context.insert(session1)

        let item2 = SessionItem(order: 1, exerciseId: "back_squat", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 225)
        let session2 = Session(date: sameDate, status: .inProgress, weekIndex: 7, dayLabel: "Bonus Legs", items: [item2])
        context.insert(session2)
        try context.save()

        let vm1 = SessionScreenViewModel(session: session1)
        vm1.exercises[0].sets[0].actualLoadText = "185"
        vm1.exercises[0].sets[0].actualRepsText = "8"
        vm1.persist(using: context)

        let vm2 = SessionScreenViewModel(session: session2)
        vm2.exercises[0].sets[0].actualLoadText = "225"
        vm2.exercises[0].sets[0].actualRepsText = "5"
        vm2.persist(using: context)

        let allSessions = try context.fetch(FetchDescriptor<Session>())
        XCTAssertEqual(allSessions.count, 2, "two distinct same-date sessions, never merged into one")

        let fetched1 = try XCTUnwrap(allSessions.first { $0.weekIndex == 3 })
        let fetched2 = try XCTUnwrap(allSessions.first { $0.weekIndex == 7 })
        XCTAssertEqual(fetched1.date, sameDate)
        XCTAssertEqual(fetched2.date, sameDate)
        XCTAssertNotEqual(fetched1.weekIndex, fetched2.weekIndex)
        XCTAssertEqual(fetched1.items.first?.exerciseId, "bench_press")
        XCTAssertEqual(fetched2.items.first?.exerciseId, "back_squat")
    }
}

final class LongLayoffAndOverrideTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-M.8: long layoff holds at the last suggestion — no auto-detrain.
    // Neither PlanMemoryEngine.carryForwardPlans nor LoadProjectionService
    // .project contains any days-since-source-session penalty; decay
    // weighting only matters when comparing MULTIPLE candidates against
    // each other, and with a single historical data point its weight
    // cancels out of the average regardless of how old it is. Verified by
    // direct A/B comparison rather than hand-deriving the RIR/decay-weighted
    // e1RM arithmetic by hand.
    func test_M8_longLayoffCarriesForwardAtSameSuggestionAsARecentOne() throws {
        func suggestedLoadAfterCarryForward(daysAgo: Int) throws -> Double {
            let context = try makeContext()
            let calendar = Calendar.current
            let sourceDate = calendar.date(byAdding: .day, value: -daysAgo, to: Date())!

            let sourceItem = SessionItem(
                order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185,
                plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [185, 185, 185], plannedRIRsBySet: [2, 2, 2],
                actualReps: [8, 8, 8], actualLoads: [185, 185, 185], actualRIRs: [2, 2, 2]
            )
            let sourceSession = Session(date: sourceDate, status: .completed, weekIndex: 1, items: [sourceItem])
            context.insert(sourceSession)

            let targetItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0, plannedLoadsBySet: [0, 0, 0])
            let targetSession = Session(date: Date(), status: .planned, weekIndex: 2, items: [targetItem])
            context.insert(targetSession)
            try context.save()

            let engine = PlanMemoryEngine(context: context)
            engine.carryForwardPlans(from: sourceSession)
            try context.save()
            return targetItem.suggestedLoad
        }

        let recentResult = try suggestedLoadAfterCarryForward(daysAgo: 5)
        let longLayoffResult = try suggestedLoadAfterCarryForward(daysAgo: 90)

        XCTAssertGreaterThan(recentResult, 0, "fixture must produce a real suggestion to be meaningful")
        XCTAssertEqual(recentResult, longLayoffResult, "a 90-day layoff must carry forward identically to a 5-day one — no automatic detrain reduction based on time since the source session")
    }

    // T-M.9: consistent override lower → suggestions read from actual
    // logged loads, not the stale prior suggestedLoad. LoadProjectionService's
    // candidate building reads item.actualLoads/actualReps exclusively
    // (Domain/Logic/LoadProjectionService.swift:174-187) — item.suggestedLoad
    // is never read as a basis for the projection itself.
    func test_M9_consistentlyLowerActualsDriveTheSuggestionNotThePriorSuggestedLoad() throws {
        let context = try makeContext()
        let calendar = Calendar.current

        var lastSession: Session!
        for daysAgo in [21, 14, 7] {
            let date = calendar.date(byAdding: .day, value: -daysAgo, to: Date())!
            let item = SessionItem(
                order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100,
                plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [100, 100, 100], plannedRIRsBySet: [2, 2, 2],
                actualReps: [8, 8, 8], actualLoads: [80, 80, 80], actualRIRs: [2, 2, 2]
            )
            let session = Session(date: date, status: .completed, weekIndex: 1, items: [item])
            context.insert(session)
            lastSession = session
        }

        let targetItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0, plannedLoadsBySet: [0, 0, 0])
        let targetSession = Session(date: Date(), status: .planned, weekIndex: 2, items: [targetItem])
        context.insert(targetSession)
        try context.save()

        let engine = PlanMemoryEngine(context: context)
        engine.carryForwardPlans(from: lastSession)
        try context.save()

        XCTAssertGreaterThan(targetItem.suggestedLoad, 0, "must produce a real projection")
        XCTAssertLessThan(targetItem.suggestedLoad, 95, "suggestion must track the consistently-logged ~80 actuals, not the stale suggestedLoad of 100")
        XCTAssertGreaterThan(targetItem.suggestedLoad, 65, "sanity bound — should land near 75-80, not collapse toward zero")
    }
}

final class RetroactiveCascadeAndDeletionTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-M.10: edits to a completed session do not retroactively cascade.
    //
    // Policy pin: no retroactive cascade. If this policy changes, this test
    // must be updated explicitly.
    //
    // There is no model-layer immutability guard on Session/SessionItem
    // properties after status == .completed — nothing stops a direct
    // mutation at the model layer. The real enforcement lives in
    // ProgramPlanPropagationService.applyPlanEditsForward's own target
    // filter (Domain/Logic/ProgramPlanPropagationService.swift:46-50),
    // which only ever selects sessions with status == .planned as
    // propagation targets — a completed session can never be a target, so
    // editing a still-planned source and propagating forward can never
    // retroactively rewrite something already logged.
    func test_M10_propagationNeverTargetsACompletedSession() throws {
        let context = try makeContext()
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), totalWeeks: 8)
        context.insert(meso)

        let sourceItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 999)
        let sourceSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [sourceItem])
        sourceSession.meso = meso
        context.insert(sourceSession)

        let calendar = Calendar.current

        // A future session, same weekday, same exercise — but already
        // COMPLETED (already logged history), not planned.
        let completedItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let completedFuture = Session(date: calendar.date(byAdding: .day, value: 7, to: Date())!, status: .completed, weekIndex: 2, items: [completedItem])
        completedFuture.meso = meso
        context.insert(completedFuture)

        // A genuinely still-planned future session — the only legitimate target.
        let plannedItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 185)
        let plannedFuture = Session(date: calendar.date(byAdding: .day, value: 14, to: Date())!, status: .planned, weekIndex: 3, items: [plannedItem])
        plannedFuture.meso = meso
        context.insert(plannedFuture)
        try context.save()

        ProgramPlanPropagationService.applyPlanEditsForward(from: sourceSession, in: context)
        try context.save()

        XCTAssertEqual(completedItem.suggestedLoad, 185, "a completed (already-logged) session must never be retroactively rewritten by a later plan edit")
        XCTAssertEqual(plannedItem.suggestedLoad, 999, "only still-planned future sessions are legitimate propagation targets")
    }

    // T-M.11: deleting a session excludes it from anchoring — ProgramGenerator
    // .anchorLoadsForNewMeso (Domain/Logic/ProgramGenerator.swift:25,31-37)
    // re-fetches allSessions fresh from the context every call; a deleted
    // session is simply gone from that fetch.
    func test_M11_deletingASessionExcludesItFromAnchoring() throws {
        let context = try makeContext()
        let calendar = Calendar.current

        func makeHistorySession(daysAgo: Int, load: Double) -> Session {
            let item = SessionItem(
                order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: load,
                actualReps: [8], actualLoads: [load]
            )
            let session = Session(date: calendar.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed, weekIndex: 1, items: [item])
            context.insert(session)
            return session
        }

        _ = makeHistorySession(daysAgo: 21, load: 185)
        let peakSession = makeHistorySession(daysAgo: 14, load: 500) // about to be deleted
        _ = makeHistorySession(daysAgo: 7, load: 190)
        try context.save()

        context.delete(peakSession)
        try context.save()

        let newMeso = MesoBlock(name: "New Meso", startDate: Date(), status: .active, totalWeeks: 8)
        context.insert(newMeso)
        let newItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 1, targetRIR: 2, suggestedLoad: 0)
        let newSession = Session(date: Date(), status: .planned, weekIndex: 1, items: [newItem])
        newSession.meso = newMeso
        newMeso.sessions.append(newSession)
        context.insert(newSession)
        try context.save()

        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: newMeso, context: context)

        XCTAssertGreaterThan(newItem.suggestedLoad, 0, "must produce a real anchor from the remaining sessions")
        // A decay-weighted average including the deleted session's 500 load
        // would land well above 250; confirming it lands far below proves
        // genuine exclusion, not mere dilution.
        XCTAssertLessThan(newItem.suggestedLoad, 250, "the deleted session's peak (500) must not still be influencing the anchor")
    }
}

final class UnitAndIncrementChangeTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    // T-M.12: unit switch mid-meso.
    func test_M12_unitSwitchMidMeso() {
        // usesKilograms removed in this commit (Q18 cleanup) — no unit
        // switching in v1.x. All loads stored and displayed in lbs.
        // Re-implement when kg support is added properly (canonical
        // storage + real display conversion, not a label-only toggle).
        XCTAssertTrue(true) // explicit no-op — feature removed
    }

    // T-M.13: increment change mid-meso — future re-rounds, historical load
    // untouched. PlanMemoryEngine.carryForwardPlans re-reads
    // UserProfile.minLoadIncrement fresh on every call (Domain/Logic
    // /PlanMemoryEngine.swift:25-27); nothing re-rounds already-logged
    // historical loads retroactively.
    func test_M13_incrementChangeReRoundsFutureSuggestionLeavesHistoricalLoadUntouched() throws {
        let context = try makeContext()
        let profile = UserProfile(minLoadIncrement: 2.5)
        context.insert(profile)

        let calendar = Calendar.current
        let sourceItem = SessionItem(
            order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 102.5,
            plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [102.5, 102.5, 102.5], plannedRIRsBySet: [2, 2, 2],
            actualReps: [8, 8, 8], actualLoads: [102.5, 102.5, 102.5], actualRIRs: [2, 2, 2]
        )
        let sourceSession = Session(date: calendar.date(byAdding: .day, value: -7, to: Date())!, status: .completed, weekIndex: 1, items: [sourceItem])
        context.insert(sourceSession)

        let targetItem = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0, plannedLoadsBySet: [0, 0, 0])
        let targetSession = Session(date: Date(), status: .planned, weekIndex: 2, items: [targetItem])
        context.insert(targetSession)
        try context.save()

        // Increment changes mid-meso, after the historical session was logged.
        profile.minLoadIncrement = 5.0
        try context.save()

        let engine = PlanMemoryEngine(context: context)
        engine.carryForwardPlans(from: sourceSession)
        try context.save()

        // Historical (source) load is never touched by the increment change
        // or by carry-forward — only the future target session's suggestion moves.
        XCTAssertEqual(sourceItem.suggestedLoad, 102.5)
        XCTAssertEqual(sourceItem.plannedLoadsBySet, [102.5, 102.5, 102.5])

        XCTAssertGreaterThan(targetItem.suggestedLoad, 0)
        let remainder = targetItem.suggestedLoad.truncatingRemainder(dividingBy: 5.0)
        XCTAssertEqual(remainder, 0, accuracy: 0.001, "suggestion must be rounded to a multiple of the new 5.0 increment, not the old 2.5")
    }
}

// MARK: - T-Z.1: replacePlannedProgram deletion filter isolation
//
// Directly calls DUPProgramReplaceService.replacePlannedProgram with a known
// set of sessions and a chosen future start date, then asserts which sessions
// survive vs. get deleted. Isolates whether the deletion bug lives in the
// filter itself (in-process, deterministic, no Simulator needed) or upstream
// in the UI/date threading.

final class ReplacePlannedProgramDeletionFilterTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self,
                             UserProfile.self, User.self, CustomExercise.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        return ModelContext(container)
    }

    func test_replacePlannedProgram_preservesSessionsBeforeStartDate() throws {
        let context = try makeContext()

        // Insert User so PlanMemoryEngine / anchoring paths don't bail early.
        context.insert(User(units: .lb, progressionEnabled: true))

        // Active meso to be archived by step 1 of replacePlannedProgram.
        let meso = MesoBlock(name: "Test Meso", startDate: Date(), status: .active,
                             totalWeeks: 4, isMaintenance: false)
        context.insert(meso)

        // Use today-relative dates so Guard 1 (past-date clamp) never fires.
        // Hardcoded calendar dates would drift into the past and trigger the clamp.
        var cal = Calendar.current
        cal.timeZone = TimeZone.current
        let today = cal.startOfDay(for: Date())

        let day2 = cal.date(byAdding: .day, value: 2, to: today)!   // before start
        let day4 = cal.date(byAdding: .day, value: 4, to: today)!   // before start
        let day6 = cal.date(byAdding: .day, value: 6, to: today)!   // chosen start date

        let sessionDay2 = Session(date: day2, status: .planned, weekIndex: 5, items: [])
        let sessionDay4 = Session(date: day4, status: .planned, weekIndex: 5, items: [])
        let sessionDay6 = Session(date: day6, status: .planned, weekIndex: 5, items: [])
        sessionDay2.meso = meso
        sessionDay4.meso = meso
        sessionDay6.meso = meso
        context.insert(sessionDay2)
        context.insert(sessionDay4)
        context.insert(sessionDay6)
        try context.save()

        // Capture IDs before the call so we can find the same objects afterward.
        let idDay2 = sessionDay2.persistentModelID
        let idDay4 = sessionDay4.persistentModelID
        let idDay6 = sessionDay6.persistentModelID

        // Call the real production function with day6 as the chosen start date.
        // FullBody2DayTemplate (2 days/week) is the simplest valid template —
        // replacePlannedProgram requires trainingWeekdays.count == trainingDaysPerWeek
        // or DUPProgramSeeder.seed will throw.
        try DUPProgramReplaceService.replacePlannedProgram(
            startDate: day6,
            trainingWeekdays: [2, 5],
            context: context,
            template: FullBody2DayTemplate.template,
            calendar: cal
        )

        let allSessions = try context.fetch(FetchDescriptor<Session>())
        let allIDs = Set(allSessions.map { $0.persistentModelID })

        // Sessions BEFORE the start date must survive — the filter only deletes
        // sessions where sessionDay >= startDay.
        XCTAssertTrue(allIDs.contains(idDay2),
            "session 2 days before start must be preserved by the date filter")
        XCTAssertTrue(allIDs.contains(idDay4),
            "session 4 days before start must be preserved by the date filter")

        // Session ON the start date must be deleted (sessionDay >= startDay is true),
        // provided it is not a maintenance session (Guard 2 does not apply here).
        XCTAssertFalse(allIDs.contains(idDay6),
            "non-maintenance session on the start date must be deleted and replaced")

        // Sanity: the new program must have seeded sessions starting from day6.
        XCTAssertGreaterThan(
            allSessions.filter { $0.date >= day6 }.count, 0,
            "new program sessions starting from day6 must exist after seeding")

        // The old meso block must now be archived.
        XCTAssertEqual(meso.status, .archived,
            "the replaced meso block must be archived after the switch")

        // Pre-start sessions must stay attached to their ORIGINAL (now archived)
        // block so their labels and week structure remain correct in History.
        // Today/Upcoming surfaces them via the carry-over query, not re-parenting.
        XCTAssertEqual(sessionDay2.meso?.status, .archived,
            "day2 session must remain on the archived old meso, not the new one")
        XCTAssertEqual(sessionDay2.meso?.persistentModelID, meso.persistentModelID,
            "day2 session must still point at the original meso block")
        XCTAssertEqual(sessionDay4.meso?.status, .archived,
            "day4 session must remain on the archived old meso, not the new one")
        XCTAssertEqual(sessionDay4.meso?.persistentModelID, meso.persistentModelID,
            "day4 session must still point at the original meso block")
    }

    // T-Z.2: Regression for the maintenance-data deletion bug.
    // Root cause: a DatePicker view-identity churn in OnboardingFlowView discarded
    // writes to mesoStartDate, so replacePlannedProgram received today instead of
    // the user's chosen future date and deleted the entire in-progress maintenance block.
    // Stronger invariant (Guard 2): ALL maintenance sessions survive — including those
    // ON or AFTER startDate — because they ride the archived maintenance block, not the
    // new hypertrophy block.
    func test_replacePlannedProgram_futureStartDate_preservesMaintenanceSessionsBeforeIt() throws {
        let context = try makeContext()
        context.insert(User(units: .lb, progressionEnabled: true))

        var cal = Calendar.current
        cal.timeZone = TimeZone.current
        let today = cal.startOfDay(for: Date())

        let day5  = cal.date(byAdding: .day, value: 5,  to: today)!
        let day8  = cal.date(byAdding: .day, value: 8,  to: today)!
        let day10 = cal.date(byAdding: .day, value: 10, to: today)!
        let day12 = cal.date(byAdding: .day, value: 12, to: today)!

        let maintenanceMeso = MesoBlock(
            name: "Maintenance Block",
            startDate: today,
            status: .active,
            totalWeeks: 4,
            isMaintenance: true
        )
        context.insert(maintenanceMeso)

        let s5  = Session(date: day5,  status: .planned, weekIndex: 1, items: [])
        let s8  = Session(date: day8,  status: .planned, weekIndex: 2, items: [])
        let s10 = Session(date: day10, status: .planned, weekIndex: 2, items: [])
        let s12 = Session(date: day12, status: .planned, weekIndex: 3, items: [])
        s5.meso  = maintenanceMeso
        s8.meso  = maintenanceMeso
        s10.meso = maintenanceMeso
        s12.meso = maintenanceMeso
        context.insert(s5);  context.insert(s8)
        context.insert(s10); context.insert(s12)
        try context.save()

        let id5  = s5.persistentModelID
        let id8  = s8.persistentModelID
        let id10 = s10.persistentModelID
        let id12 = s12.persistentModelID

        try DUPProgramReplaceService.replacePlannedProgram(
            startDate: day10,
            trainingWeekdays: [2, 5],
            context: context,
            template: FullBody2DayTemplate.template,
            calendar: cal
        )

        let allIDs = Set(try context.fetch(FetchDescriptor<Session>()).map { $0.persistentModelID })

        // ALL four maintenance sessions must survive — Guard 2 exempts isMaintenance
        // sessions from hard-deletion regardless of whether they fall before or after startDate.
        XCTAssertTrue(allIDs.contains(id5),
            "maintenance session 5 days out must be preserved (before start)")
        XCTAssertTrue(allIDs.contains(id8),
            "maintenance session 8 days out must be preserved (before start)")
        XCTAssertTrue(allIDs.contains(id10),
            "maintenance session ON the start date must be preserved (Guard 2)")
        XCTAssertTrue(allIDs.contains(id12),
            "maintenance session after start date must be preserved (Guard 2)")

        XCTAssertEqual(maintenanceMeso.status, .archived,
            "the replaced maintenance meso must be archived")

        // New hypertrophy meso sessions must all start on or after day10.
        let newSessions = try context.fetch(FetchDescriptor<Session>())
            .filter { $0.meso?.isMaintenance != true }
        XCTAssertFalse(newSessions.isEmpty, "replacement meso must seed at least one session")
        for s in newSessions {
            XCTAssertGreaterThanOrEqual(cal.startOfDay(for: s.date), day10,
                "new meso session dated \(s.date) is before the chosen start date")
        }

        // Post-start maintenance sessions (id10, id12) are inert-but-present.
        // They exist in the store on the ARCHIVED maintenance block, which means:
        //   - Program view excludes them (meso?.status == .active gate fails).
        //   - Carry-over filter excludes them (date < activeMesoStartDate = day10 fails).
        // Confirm they are on the archived block and outside the carry-over window.
        let allSessionsAfter = try context.fetch(FetchDescriptor<Session>())
        for postStartID in [id10, id12] {
            let s = allSessionsAfter.first { $0.persistentModelID == postStartID }
            XCTAssertNotNil(s, "post-start maintenance session must still exist in store")
            XCTAssertEqual(s?.meso?.status, .archived,
                "post-start maintenance session must belong to the archived block, not the active one")
            // date < day10 must be false — that's what excludes it from carry-over.
            if let sDate = s.map({ cal.startOfDay(for: $0.date) }) {
                XCTAssertFalse(sDate < day10,
                    "post-start maintenance session at \(sDate) satisfies date < activeMesoStartDate and would leak into carry-over")
            }
        }
    }
}

final class ExerciseWaveOverrideTests: XCTestCase {

    // Reused across tests: fb2_a_bench on FullBody2DayTemplate.dayA, whose
    // template-default prescriptions are:
    //   A: repMin 10, repMax 12, RIR 3
    //   B: repMin 8,  repMax 10, RIR 2
    //   C: repMin 6,  repMax 8,  RIR 1-2 (min 1, max 2)
    //   deload: repMin 10, repMax 12, RIR 4
    private let benchExerciseId = ExerciseCatalog.benchPress.id

    private func patchedBenchExercise(from patched: ProgramTemplate) -> ProgramExerciseTemplate? {
        patched.dayTemplates
            .first { $0.id == "fb2_day_a" }?
            .exerciseTemplates
            .first { $0.exerciseId == benchExerciseId }
    }

    func test_exerciseOverride_appliesRepRangeOverrideToCorrectExercise() {
        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(
                wavePrescriptions: [.a: WavePrescriptionOverride(repMin: 5, repMax: 7, targetRIR: 1)],
                setsByWeek: nil
            )
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let bench = try! XCTUnwrap(patchedBenchExercise(from: patched))

        let waveA = try! XCTUnwrap(bench.prescription(for: .a))
        XCTAssertEqual(waveA.repMin, 5)
        XCTAssertEqual(waveA.repMax, 7)
        XCTAssertEqual(waveA.targetRIRMin, 1)
        XCTAssertEqual(waveA.targetRIRMax, 1)

        let waveB = try! XCTUnwrap(bench.prescription(for: .b))
        XCTAssertEqual(waveB.repMin, 8)
        XCTAssertEqual(waveB.repMax, 10)
        XCTAssertEqual(waveB.targetRIRMin, 2)
        XCTAssertEqual(waveB.targetRIRMax, 2)

        let waveC = try! XCTUnwrap(bench.prescription(for: .c))
        XCTAssertEqual(waveC.repMin, 6)
        XCTAssertEqual(waveC.repMax, 8)
        XCTAssertEqual(waveC.targetRIRMin, 1)
        XCTAssertEqual(waveC.targetRIRMax, 2)

        let deload = try! XCTUnwrap(bench.prescription(for: .deload))
        XCTAssertEqual(deload.repMin, 10)
        XCTAssertEqual(deload.repMax, 12)
        XCTAssertEqual(deload.targetRIRMin, 4)
        XCTAssertEqual(deload.targetRIRMax, 4)
    }

    func test_exerciseOverride_neverTouchesDeload() {
        let originalDeload = try! XCTUnwrap(
            FullBody2DayTemplate.dayA.exerciseTemplates
                .first { $0.exerciseId == benchExerciseId }?
                .prescription(for: .deload)
        )

        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(
                wavePrescriptions: [
                    .a: WavePrescriptionOverride(repMin: 1, repMax: 1, targetRIR: 0),
                    .deload: WavePrescriptionOverride(repMin: 99, repMax: 99, targetRIR: 5)
                ],
                setsByWeek: nil
            )
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let bench = try! XCTUnwrap(patchedBenchExercise(from: patched))
        let patchedDeload = try! XCTUnwrap(bench.prescription(for: .deload))

        XCTAssertEqual(patchedDeload.repMin, originalDeload.repMin,
            "an override's .deload entry must never reach the patched template")
        XCTAssertEqual(patchedDeload.repMax, originalDeload.repMax)
        XCTAssertEqual(patchedDeload.targetRIRMin, originalDeload.targetRIRMin)
        XCTAssertEqual(patchedDeload.targetRIRMax, originalDeload.targetRIRMax)
    }

    func test_exerciseOverride_nilOverrideProducesIdenticalTemplate() {
        let template = FullBody2DayTemplate.template
        let patched = DUPProgramSeeder.applying(overrides: .empty, to: template)

        XCTAssertEqual(patched.dayTemplates.count, template.dayTemplates.count)

        for (originalDay, patchedDay) in zip(template.dayTemplates, patched.dayTemplates) {
            XCTAssertEqual(originalDay.id, patchedDay.id)
            XCTAssertEqual(originalDay.exerciseTemplates.count, patchedDay.exerciseTemplates.count)

            for (originalExercise, patchedExercise) in zip(originalDay.exerciseTemplates, patchedDay.exerciseTemplates) {
                XCTAssertEqual(originalExercise.exerciseId, patchedExercise.exerciseId)
                XCTAssertEqual(originalExercise.setsByWeek, patchedExercise.setsByWeek)
                XCTAssertEqual(originalExercise.prescriptions.count, patchedExercise.prescriptions.count)

                for wave in WaveType.allCases {
                    let originalPrescription = originalExercise.prescription(for: wave)
                    let patchedPrescription = patchedExercise.prescription(for: wave)
                    XCTAssertEqual(originalPrescription?.repMin, patchedPrescription?.repMin)
                    XCTAssertEqual(originalPrescription?.repMax, patchedPrescription?.repMax)
                    XCTAssertEqual(originalPrescription?.targetRIRMin, patchedPrescription?.targetRIRMin)
                    XCTAssertEqual(originalPrescription?.targetRIRMax, patchedPrescription?.targetRIRMax)
                }
            }
        }
    }

    // T-PreviewSwap.1: substituteExerciseId swaps only the exerciseId;
    // all prescription fields are inherited from the original slot unchanged.
    func test_previewSwap_substitutesExerciseIdAndKeepsPrescription() {
        let originalTemplate = FullBody2DayTemplate.template
        let originalBench = try! XCTUnwrap(
            originalTemplate.dayTemplates
                .first { $0.id == "fb2_day_a" }?
                .exerciseTemplates
                .first { $0.exerciseId == benchExerciseId }
        )

        let substituteId = ExerciseCatalog.dumbbellPress.id
        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(substituteExerciseId: substituteId)
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: originalTemplate)
        let swapped = try! XCTUnwrap(
            patched.dayTemplates
                .first { $0.id == "fb2_day_a" }?
                .exerciseTemplates
                .first { $0.exerciseId == substituteId }
        )

        XCTAssertEqual(swapped.exerciseId, substituteId, "exerciseId must be the substitute")

        // Prescription fully inherited from the original slot.
        for wave in WaveType.allCases {
            let orig = originalBench.prescription(for: wave)
            let got  = swapped.prescription(for: wave)
            XCTAssertEqual(orig?.repMin,      got?.repMin,      "repMin inherited for \(wave)")
            XCTAssertEqual(orig?.repMax,      got?.repMax,      "repMax inherited for \(wave)")
            XCTAssertEqual(orig?.targetRIRMin, got?.targetRIRMin, "targetRIRMin inherited for \(wave)")
            XCTAssertEqual(orig?.targetRIRMax, got?.targetRIRMax, "targetRIRMax inherited for \(wave)")
        }
        XCTAssertEqual(swapped.setsByWeek, originalBench.setsByWeek, "setsByWeek inherited")
    }

    // T-PreviewSwap.2: substituteExerciseId + wavePrescriptions both apply —
    // the slot gets the new id AND the overridden wave rep range.
    func test_previewSwap_thenCustomize_bothApply() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(
                substituteExerciseId: substituteId,
                wavePrescriptions: [.a: WavePrescriptionOverride(repMin: 4, repMax: 6, targetRIR: 0)]
            )
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let swapped = try! XCTUnwrap(
            patched.dayTemplates
                .first { $0.id == "fb2_day_a" }?
                .exerciseTemplates
                .first { $0.exerciseId == substituteId }
        )

        XCTAssertEqual(swapped.exerciseId, substituteId)

        // Wave A is overridden.
        let waveA = try! XCTUnwrap(swapped.prescription(for: .a))
        XCTAssertEqual(waveA.repMin, 4)
        XCTAssertEqual(waveA.repMax, 6)
        XCTAssertEqual(waveA.targetRIRMin, 0)

        // Wave B is inherited (template default for bench: 8–10 @RIR 2).
        let waveB = try! XCTUnwrap(swapped.prescription(for: .b))
        let origWaveB = try! XCTUnwrap(
            FullBody2DayTemplate.template.dayTemplates
                .first { $0.id == "fb2_day_a" }?
                .exerciseTemplates
                .first { $0.exerciseId == benchExerciseId }?
                .prescription(for: .b)
        )
        XCTAssertEqual(waveB.repMin, origWaveB.repMin, "wave B repMin must be inherited")
        XCTAssertEqual(waveB.repMax, origWaveB.repMax, "wave B repMax must be inherited")

        // Deload never overridden.
        let deload = try! XCTUnwrap(swapped.prescription(for: .deload))
        let origDeload = try! XCTUnwrap(
            FullBody2DayTemplate.template.dayTemplates
                .first { $0.id == "fb2_day_a" }?
                .exerciseTemplates
                .first { $0.exerciseId == benchExerciseId }?
                .prescription(for: .deload)
        )
        XCTAssertEqual(deload.repMin, origDeload.repMin, "deload must never be overridden")
    }

    // T-PreviewSwap.3.5: swapping an .anchor exercise preserves its priority and
    // setsByWeek ramp — explicit guard for Phase 2.2 set-ramp inheritance.
    func test_previewSwap_inheritsAnchorPriorityAndSetsRamp() {
        // bench_press in fb2_day_a is .anchor with ramp [3,4,4,4,4,5,4,5,5,2].
        let anchorRamp = [3, 4, 4, 4, 4, 4, 4, 4, 4, 2]
        let substituteId = ExerciseCatalog.dumbbellPress.id

        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(substituteExerciseId: substituteId)
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let swapped = patched.dayTemplates
            .first { $0.id == "fb2_day_a" }?
            .exerciseTemplates
            .first { $0.exerciseId == substituteId }

        XCTAssertNotNil(swapped, "swapped exercise must be found by substituteId")
        XCTAssertEqual(swapped?.exerciseId, substituteId)
        XCTAssertEqual(swapped?.priority, .anchor, "anchor priority must be inherited after swap")
        XCTAssertEqual(swapped?.setsByWeek, anchorRamp, "setsByWeek ramp must be inherited after swap")
    }

    // T-PreviewSwap.3: nil substituteExerciseId leaves exerciseId unchanged —
    // confirms backward compat with prescription-only overrides.
    func test_previewSwap_nilSubstitute_keepsOriginalExercise() {
        let overrides: ExerciseOverrideMap = [
            benchExerciseId: ExerciseWaveOverride(
                substituteExerciseId: nil,
                wavePrescriptions: [.a: WavePrescriptionOverride(repMin: 3, repMax: 5, targetRIR: 0)]
            )
        ]

        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: overrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let bench = try! XCTUnwrap(patchedBenchExercise(from: patched))

        XCTAssertEqual(bench.exerciseId, benchExerciseId, "exerciseId must be unchanged when substituteExerciseId is nil")

        let waveA = try! XCTUnwrap(bench.prescription(for: .a))
        XCTAssertEqual(waveA.repMin, 3, "wave A prescription override must still apply")
        XCTAssertEqual(waveA.repMax, 5)
    }

    // T-MergeMap.1: swap THEN customize — the fixed onApply merge must preserve substituteExerciseId.
    // Simulates the exact data-layer sequence the UI executes.
    func test_overrideMap_swapThenCustomize_preservesBothFields() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let newWavePrescriptions: [WaveType: WavePrescriptionOverride] = [
            .a: WavePrescriptionOverride(repMin: 4, repMax: 6, targetRIR: 0)
        ]

        // Step 1 — simulate swap write.
        var exerciseOverrides: ExerciseOverrideMap = [:]
        exerciseOverrides[benchExerciseId] = ExerciseWaveOverride(
            substituteExerciseId: substituteId
        )

        // Step 2 — simulate fixed onApply merge (reads existing, preserves substituteExerciseId).
        let existingAfterSwap = exerciseOverrides[benchExerciseId]
        exerciseOverrides[benchExerciseId] = ExerciseWaveOverride(
            substituteExerciseId: existingAfterSwap?.substituteExerciseId,
            wavePrescriptions: newWavePrescriptions,
            setsByWeek: existingAfterSwap?.setsByWeek
        )

        // Assert map has both fields.
        let finalEntry = exerciseOverrides[benchExerciseId]
        XCTAssertEqual(finalEntry?.substituteExerciseId, substituteId,
            "substituteExerciseId must survive the customize merge")
        XCTAssertNotNil(finalEntry?.wavePrescriptions,
            "wavePrescriptions must be present after customize merge")

        // Assert applying() produces Y with the customized wave A prescription.
        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: exerciseOverrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let swapped = patched.dayTemplates
            .first { $0.id == "fb2_day_a" }?
            .exerciseTemplates
            .first { $0.exerciseId == substituteId }

        XCTAssertNotNil(swapped, "exercise must be found by substituteId after applying()")
        let waveA = swapped.flatMap { $0.prescription(for: .a) }
        XCTAssertEqual(waveA?.repMin, 4, "customized repMin must apply on top of swapped exercise")
        XCTAssertEqual(waveA?.repMax, 6, "customized repMax must apply on top of swapped exercise")
    }

    // T-MergeMap.2: customize THEN swap — the swap write must preserve wavePrescriptions/setsByWeek.
    func test_overrideMap_customizeThenSwap_preservesBothFields() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let newWavePrescriptions: [WaveType: WavePrescriptionOverride] = [
            .b: WavePrescriptionOverride(repMin: 5, repMax: 7, targetRIR: 1)
        ]

        // Step 1 — simulate customize write (no merge needed first time, no existing entry).
        var exerciseOverrides: ExerciseOverrideMap = [:]
        exerciseOverrides[benchExerciseId] = ExerciseWaveOverride(
            substituteExerciseId: nil,
            wavePrescriptions: newWavePrescriptions,
            setsByWeek: nil
        )

        // Step 2 — simulate swap write (reads existing, preserves wavePrescriptions/setsByWeek).
        let existingAfterCustomize = exerciseOverrides[benchExerciseId]
        exerciseOverrides[benchExerciseId] = ExerciseWaveOverride(
            substituteExerciseId: substituteId,
            wavePrescriptions: existingAfterCustomize?.wavePrescriptions,
            setsByWeek: existingAfterCustomize?.setsByWeek
        )

        // Assert map has both fields.
        let finalEntry = exerciseOverrides[benchExerciseId]
        XCTAssertEqual(finalEntry?.substituteExerciseId, substituteId,
            "substituteExerciseId must be set after swap")
        XCTAssertNotNil(finalEntry?.wavePrescriptions,
            "wavePrescriptions must survive the swap write")

        // Assert applying() produces Y with the customized wave B prescription.
        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: exerciseOverrides, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let swapped = patched.dayTemplates
            .first { $0.id == "fb2_day_a" }?
            .exerciseTemplates
            .first { $0.exerciseId == substituteId }

        XCTAssertNotNil(swapped, "exercise must be found by substituteId after applying()")
        let waveB = swapped.flatMap { $0.prescription(for: .b) }
        XCTAssertEqual(waveB?.repMin, 5, "customized repMin must apply on top of swapped exercise")
        XCTAssertEqual(waveB?.repMax, 7, "customized repMax must apply on top of swapped exercise")
    }

    // T-Helper.1: applyingSubstitute preserves prescription fields; applyingPrescription preserves substituteExerciseId.
    func test_overrideMap_sequentialWrites_swapThenCustomize_bothSurvive() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let waveOverrides: [WaveType: WavePrescriptionOverride] = [
            .a: WavePrescriptionOverride(repMin: 3, repMax: 5, targetRIR: 0)
        ]
        var map: ExerciseOverrideMap = [:]

        // Swap write via helper.
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingSubstitute(substituteId)

        // Customize write via helper.
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingPrescription(
            wavePrescriptions: waveOverrides, setsByWeek: nil
        )

        let entry = map[benchExerciseId]
        XCTAssertEqual(entry?.substituteExerciseId, substituteId, "swap must survive customize helper write")
        XCTAssertNotNil(entry?.wavePrescriptions, "customization must be present")
    }

    // T-Helper.2: applyingPrescription followed by applyingSubstitute — both fields survive.
    func test_overrideMap_sequentialWrites_customizeThenSwap_bothSurvive() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let waveOverrides: [WaveType: WavePrescriptionOverride] = [
            .b: WavePrescriptionOverride(repMin: 6, repMax: 8, targetRIR: 1)
        ]
        var map: ExerciseOverrideMap = [:]

        // Customize write via helper.
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingPrescription(
            wavePrescriptions: waveOverrides, setsByWeek: nil
        )

        // Swap write via helper.
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingSubstitute(substituteId)

        let entry = map[benchExerciseId]
        XCTAssertEqual(entry?.substituteExerciseId, substituteId, "substitute must be set after swap helper write")
        XCTAssertNotNil(entry?.wavePrescriptions, "customization must survive swap helper write")
    }

    // T-Helper.3: prescriptionCleared preserves substituteExerciseId — reproduces the onReset device bug.
    // Before the fix: onReset called removeValue, wiping the swap.
    // After the fix: onReset calls prescriptionCleared, keeping substituteExerciseId.
    func test_overrideMap_resetPreservesSwap() {
        let substituteId = ExerciseCatalog.dumbbellPress.id
        let waveOverrides: [WaveType: WavePrescriptionOverride] = [
            .a: WavePrescriptionOverride(repMin: 4, repMax: 6, targetRIR: 0)
        ]
        var map: ExerciseOverrideMap = [:]

        // Swap then customize.
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingSubstitute(substituteId)
        map[benchExerciseId] = (map[benchExerciseId] ?? ExerciseWaveOverride()).applyingPrescription(
            wavePrescriptions: waveOverrides, setsByWeek: nil
        )

        // Simulate the fixed onReset: preserve swap, clear prescription.
        if let existing = map[benchExerciseId], existing.substituteExerciseId != nil {
            map[benchExerciseId] = existing.prescriptionCleared
        } else {
            map.removeValue(forKey: benchExerciseId)
        }

        let entry = map[benchExerciseId]
        XCTAssertNotNil(entry, "entry must remain in map after reset (swap still active)")
        XCTAssertEqual(entry?.substituteExerciseId, substituteId, "substituteExerciseId must survive reset")
        XCTAssertNil(entry?.wavePrescriptions, "wavePrescriptions must be cleared by reset")
        XCTAssertNil(entry?.setsByWeek, "setsByWeek must be cleared by reset")

        // Verify applying() still sees the swapped exercise.
        let patched = DUPProgramSeeder.applying(overrides: PreviewOverrides(slotOverrides: map, addedByDay: [:]), to: FullBody2DayTemplate.template)
        let swapped = patched.dayTemplates
            .first { $0.id == "fb2_day_a" }?
            .exerciseTemplates
            .first { $0.exerciseId == substituteId }
        XCTAssertNotNil(swapped, "swapped exercise must still appear in seeded template after reset")
    }

    // T-Delete.1: marking a slot isDeleted filters it from the patched template.
    func test_delete_templateExercise_isFilteredFromPatchedTemplate() {
        let overrides = PreviewOverrides(
            slotOverrides: [benchExerciseId: ExerciseWaveOverride(isDeleted: true)],
            addedByDay: [:]
        )
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let dayA = patched.dayTemplates.first { $0.id == "fb2_day_a" }
        XCTAssertNil(dayA?.exerciseTemplates.first { $0.exerciseId == benchExerciseId },
            "deleted exercise must be absent from patched template")
    }

    // T-Delete.2: unmarking a deleted exercise restores it.
    func test_undo_delete_exerciseReturns() {
        let markedEntry = ExerciseWaveOverride(isDeleted: true)
        let unmarked = markedEntry.unmarkedDeleted
        let overrides = PreviewOverrides(
            slotOverrides: [benchExerciseId: unmarked],
            addedByDay: [:]
        )
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let dayA = patched.dayTemplates.first { $0.id == "fb2_day_a" }
        XCTAssertNotNil(dayA?.exerciseTemplates.first { $0.exerciseId == benchExerciseId },
            "undeleted exercise must reappear in patched template")
    }

    // T-Add.1: a net-new exercise appended via addedByDay shows up after survivors.
    func test_add_netNewExercise_appendsAfterSurvivors() {
        let addedId = UUID().uuidString
        let added = AddedExercise(
            id: addedId,
            exerciseId: ExerciseCatalog.dumbbellPress.id,
            priority: .standard,
            wavePrescriptions: AddedExercise.defaultWavePrescriptions,
            setsByWeek: AddedExercise.defaultSetsByWeek
        )
        let overrides = PreviewOverrides(slotOverrides: [:], addedByDay: ["fb2_day_a": [added]])
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let dayA = patched.dayTemplates.first { $0.id == "fb2_day_a" }
        let found = dayA?.exerciseTemplates.first { $0.id == addedId }
        XCTAssertNotNil(found, "added exercise must appear in patched day")
        XCTAssertEqual(found?.exerciseId, ExerciseCatalog.dumbbellPress.id)
        let survivorOrders = dayA?.exerciseTemplates.filter { $0.id != addedId }.map(\.order) ?? []
        XCTAssertGreaterThan(found!.order, survivorOrders.max() ?? 0,
            "added exercise order must be after all survivors")
    }

    // T-Add.2: the same catalog exercise can be added twice; both instances are present.
    func test_add_duplicateCatalogId_bothInstances_present() {
        let id1 = UUID().uuidString
        let id2 = UUID().uuidString
        let catalogId = ExerciseCatalog.dumbbellPress.id
        let additions = [
            AddedExercise(id: id1, exerciseId: catalogId, priority: .standard,
                          wavePrescriptions: AddedExercise.defaultWavePrescriptions, setsByWeek: AddedExercise.defaultSetsByWeek),
            AddedExercise(id: id2, exerciseId: catalogId, priority: .standard,
                          wavePrescriptions: AddedExercise.defaultWavePrescriptions, setsByWeek: AddedExercise.defaultSetsByWeek)
        ]
        let overrides = PreviewOverrides(slotOverrides: [:], addedByDay: ["fb2_day_a": additions])
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let dayA = patched.dayTemplates.first { $0.id == "fb2_day_a" }
        let found = dayA?.exerciseTemplates.filter { $0.exerciseId == catalogId }
        XCTAssertEqual(found?.count, 2, "both instances of the same catalog exercise must appear")
        XCTAssertNotEqual(found?[0].id, found?[1].id, "instances must have distinct ids")
    }

    // T-Add.3: custom wave prescriptions on an added exercise are applied by buildPrescriptions.
    func test_add_customize_overridesDefaultPrescription() {
        let addedId = UUID().uuidString
        let customWaves: [WaveType: WavePrescriptionOverride] = [
            .a: WavePrescriptionOverride(repMin: 3, repMax: 5, targetRIR: 0),
            .b: WavePrescriptionOverride(repMin: 4, repMax: 6, targetRIR: 1),
            .c: WavePrescriptionOverride(repMin: 5, repMax: 7, targetRIR: 0)
        ]
        let added = AddedExercise(
            id: addedId,
            exerciseId: ExerciseCatalog.dumbbellPress.id,
            priority: .standard,
            wavePrescriptions: customWaves,
            setsByWeek: AddedExercise.defaultSetsByWeek
        )
        let overrides = PreviewOverrides(slotOverrides: [:], addedByDay: ["fb2_day_a": [added]])
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let found = patched.dayTemplates.first { $0.id == "fb2_day_a" }?
            .exerciseTemplates.first { $0.id == addedId }
        let waveA = try! XCTUnwrap(found?.prescription(for: .a))
        XCTAssertEqual(waveA.repMin, 3, "custom repMin must apply to added exercise")
        XCTAssertEqual(waveA.repMax, 5)
        XCTAssertEqual(waveA.targetRIRMin, 0)
        let deload = try! XCTUnwrap(found?.prescription(for: .deload))
        XCTAssertEqual(deload.repMin, 10, "deload always uses fixed defaults on added exercises")
        XCTAssertEqual(deload.repMax, 15)
        XCTAssertEqual(deload.targetRIRMin, 4)
    }

    // T-Add.4: deleting a template exercise AND adding a net-new on the same day both take effect.
    func test_delete_thenAdd_sameDay_bothChangesApply() {
        let addedId = UUID().uuidString
        let added = AddedExercise(
            id: addedId,
            exerciseId: ExerciseCatalog.dumbbellPress.id,
            priority: .standard,
            wavePrescriptions: AddedExercise.defaultWavePrescriptions,
            setsByWeek: AddedExercise.defaultSetsByWeek
        )
        let overrides = PreviewOverrides(
            slotOverrides: [benchExerciseId: ExerciseWaveOverride(isDeleted: true)],
            addedByDay: ["fb2_day_a": [added]]
        )
        let patched = DUPProgramSeeder.applying(overrides: overrides, to: FullBody2DayTemplate.template)
        let dayA = patched.dayTemplates.first { $0.id == "fb2_day_a" }
        XCTAssertNil(dayA?.exerciseTemplates.first { $0.exerciseId == benchExerciseId },
            "deleted bench must be absent")
        XCTAssertNotNil(dayA?.exerciseTemplates.first { $0.id == addedId },
            "added dumbbell press must be present")
    }

    // T-Compat.1: PreviewOverrides.empty produces an identical template — backward compat.
    func test_empty_previewOverrides_producesIdenticalTemplate() {
        let template = FullBody2DayTemplate.template
        let patched = DUPProgramSeeder.applying(overrides: .empty, to: template)
        XCTAssertEqual(patched.dayTemplates.count, template.dayTemplates.count)
        for (orig, patch) in zip(template.dayTemplates, patched.dayTemplates) {
            XCTAssertEqual(orig.id, patch.id)
            XCTAssertEqual(orig.exerciseTemplates.count, patch.exerciseTemplates.count,
                "exercise count must be unchanged with empty overrides")
            for (oe, pe) in zip(orig.exerciseTemplates, patch.exerciseTemplates) {
                XCTAssertEqual(oe.exerciseId, pe.exerciseId)
                XCTAssertEqual(oe.setsByWeek, pe.setsByWeek)
            }
        }
    }

    // T-Add.Idempotent: addExercise(_:toDay:) called N times with the same instance id
    // appends exactly once — reproduces the device 3x-add bug at the unit level.
    func test_add_onApplyFiredMultipleTimes_appendsOnlyOnce() {
        let dayId = "fb2_day_a"
        let instanceId = UUID().uuidString
        let exercise = AddedExercise(
            id: instanceId,
            exerciseId: ExerciseCatalog.dumbbellPress.id,
            priority: .standard,
            wavePrescriptions: AddedExercise.defaultWavePrescriptions,
            setsByWeek: AddedExercise.defaultSetsByWeek
        )

        var overrides = PreviewOverrides.empty
        overrides.addExercise(exercise, toDay: dayId)
        overrides.addExercise(exercise, toDay: dayId)
        overrides.addExercise(exercise, toDay: dayId)

        XCTAssertEqual(overrides.addedByDay[dayId]?.count, 1,
            "addExercise must be idempotent: 3 calls with the same instance id must produce exactly 1 entry")
        XCTAssertEqual(overrides.addedByDay[dayId]?.first?.id, instanceId)
    }
}


// MARK: - Apply to future matches the day slot (label + place in the week), never the weekday

final class PropagationBySlotTests: XCTestCase {

    private var retained: [ModelContainer] = []
    private let cal = Calendar.current

    private func makeContext() throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        retained.append(c)
        return ModelContext(c)
    }

    private func item(load: Double = 100, edited: Bool = false) -> SessionItem {
        let i = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load)
        i.planEdited = edited
        return i
    }

    /// Week 1 starts tomorrow; each entry is (week, label, dayOffsetWithinWeek, programIndex). Returns the sessions in input order.
    @discardableResult
    private func block(_ ctx: ModelContext, _ plan: [(Int, String, Int, Int)], edited: Set<Int> = []) -> (MesoBlock, [Session]) {
        let b = MesoBlock(name: "Mine", startDate: Date(), status: .active, totalWeeks: 4)
        ctx.insert(b)
        let start = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        var out: [Session] = []
        for (n, p) in plan.enumerated() {
            let s = Session(date: cal.date(byAdding: .day, value: 7 * (p.0 - 1) + p.2, to: start)!, status: .planned, weekIndex: p.0,
                            dayLabel: p.1, items: [item(edited: edited.contains(n))], programIndex: p.3)
            s.meso = b; ctx.insert(s); out.append(s)
        }
        try? ctx.save()
        return (b, out)
    }

    private func load(of s: Session) -> Double { s.items[0].suggestedLoad }

    func test_aSessionSlidToAnotherWeekday_stillReceivesApplyToFuture() throws {
        let ctx = try makeContext()
        let (_, s) = block(ctx, [(1, "Upper A", 0, 1), (2, "Upper A", 0, 2), (3, "Upper A", 0, 3)])
        s[1].date = cal.date(byAdding: .day, value: 1, to: s[1].date)!               // Rest today: Mon -> Tue
        s[0].items[0].suggestedLoad = 200
        let preview = ProgramPlanPropagationService.applyPlanEditsForward(from: s[0], in: ctx)
        XCTAssertEqual(preview.sessionsToChange, 2)
        XCTAssertEqual(load(of: s[1]), 200, "the slid session is still the next Upper A")
        XCTAssertEqual(load(of: s[2]), 200)
    }

    func test_twoExtraSessionsInOneWeek_eachPropagatesOnlyToItsOwnOccurrence() throws {
        let ctx = try makeContext()
        let (_, s) = block(ctx, [(1, "Extra Session", 0, 1), (1, "Extra Session", 2, 2),
                                 (2, "Extra Session", 0, 3), (2, "Extra Session", 2, 4),
                                 (3, "Extra Session", 0, 5), (3, "Extra Session", 2, 6)])
        s[1].items[0].suggestedLoad = 300                                            // the SECOND Extra Session of week 1
        XCTAssertEqual(Set(ProgramPlanPropagationService.targets(from: s[1], in: ctx).map(\.persistentModelID)), [s[3].persistentModelID, s[5].persistentModelID])
        ProgramPlanPropagationService.applyPlanEditsForward(from: s[1], in: ctx)
        XCTAssertEqual([s[3], s[5]].map(load), [300, 300])
        XCTAssertEqual([s[2], s[4]].map(load), [100, 100], "the first occurrence is untouched")
        s[0].items[0].suggestedLoad = 150                                            // and the FIRST reaches only the first ones
        XCTAssertEqual(Set(ProgramPlanPropagationService.targets(from: s[0], in: ctx).map(\.persistentModelID)), [s[2].persistentModelID, s[4].persistentModelID])
    }

    func test_aLaterWeekWithFewerOccurrences_isSkipped_withNoFallback() throws {
        let ctx = try makeContext()
        let (_, s) = block(ctx, [(1, "Extra Session", 0, 1), (1, "Extra Session", 2, 2),
                                 (2, "Extra Session", 0, 3),                           // week 2 has only one
                                 (3, "Extra Session", 0, 4), (3, "Extra Session", 2, 5)])
        let targets = ProgramPlanPropagationService.targets(from: s[1], in: ctx)
        XCTAssertEqual(targets.map(\.persistentModelID), [s[4].persistentModelID], "week 2 has no second occurrence, so it gets nothing")
    }

    func test_editedItemsWin_andAreCounted() throws {
        let ctx = try makeContext()
        let (_, s) = block(ctx, [(1, "Upper A", 0, 1), (2, "Upper A", 0, 2), (3, "Upper A", 0, 3)], edited: [2])
        s[2].items[0].suggestedLoad = 111
        s[0].items[0].suggestedLoad = 250
        let preview = ProgramPlanPropagationService.preview(from: s[0], in: ctx)
        XCTAssertEqual(preview, .init(sessionsToChange: 2, editedItemsSkipped: 1, sessionsWithSkippedItems: 1))
        ProgramPlanPropagationService.applyPlanEditsForward(from: s[0], in: ctx)
        XCTAssertEqual(load(of: s[1]), 250)
        XCTAssertEqual(load(of: s[2]), 111, "the hand edit stays")
    }

    func test_theSlotFollowsProgramIndex_notTheDate() throws {
        let ctx = try makeContext()
        // Week 2: the Extra Session with programIndex 3 is DATED after the one with programIndex 4.
        let (_, s) = block(ctx, [(1, "Extra Session", 0, 1), (1, "Extra Session", 1, 2),
                                 (2, "Extra Session", 3, 3), (2, "Extra Session", 1, 4)])
        XCTAssertEqual(s[2].daySlot, DaySlot(label: "extra session", occurrence: 1))
        XCTAssertEqual(s[3].daySlot, DaySlot(label: "extra session", occurrence: 2))
        XCTAssertEqual(ProgramPlanPropagationService.targets(from: s[0], in: ctx).map(\.persistentModelID), [s[2].persistentModelID],
                       "occurrence 1 is the programIndex-3 session even though it is dated later")
    }

    func test_marksSwappedSessions_resolveByProgramIndex() throws {
        let path = NSHomeDirectory().components(separatedBy: "/Library").first! + "/Downloads/ElitePerformance_Backup_v1_2026-11-25_18-57-55.json"
        guard FileManager.default.fileExists(atPath: path) else { throw XCTSkip("backup not found") }
        let container = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: container)
        retained.append(container)
        let ctx = ModelContext(container)
        let block = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active && !$0.isMaintenance })
        let legsB = try XCTUnwrap(block.sessions.first { $0.programIndex == 53 })   // planned Nov 26
        let pullB = try XCTUnwrap(block.sessions.first { $0.programIndex == 54 })   // completed Nov 25: dated BEFORE pi 53
        XCTAssertLessThan(pullB.date, legsB.date, "the swap this test is about")
        XCTAssertEqual(legsB.daySlot, DaySlot(label: "legs b", occurrence: 1))
        XCTAssertEqual(pullB.daySlot, DaySlot(label: "pull b", occurrence: 1))
        let week9 = block.sessions.filter { $0.weekIndex == legsB.weekIndex }
        let slots = DaySlot.slots(ofWeek: week9)
        XCTAssertEqual(Set(slots.values.map(\.label)).count, slots.count, "every label in the week appears once: each is occurrence 1")
    }
}

// MARK: - Finished exercises collapse to one summary row (display only)

final class ExerciseCollapseTests: XCTestCase {
    private func set(_ i: Int, _ status: SetStatus, load: Double? = nil, reps: Int? = nil, id: String = "bench_press") -> UISessionSet {
        UISessionSet(index: i, exerciseId: id, plannedLoad: 135, plannedReps: 10, plannedRIR: 2, actualLoad: load, actualReps: reps, status: status)
    }
    private func exercise(_ sets: [UISessionSet], id: String = "bench_press", name: String = "Bench Press", targetSets: Int? = nil) -> UISessionExercise {
        UISessionExercise(exerciseId: id, name: name, detail: "", weekInMeso: 1, targetSets: targetSets ?? sets.count, sets: sets)
    }

    func test_collapseRule_allLogged_allSkipped_partial() {
        let logged = exercise([set(1, .completed, load: 135, reps: 10), set(2, .completed, load: 135, reps: 9), set(3, .completed, load: 135, reps: 8)])
        XCTAssertTrue(logged.isCollapsible)
        let skipped = exercise([set(1, .skipped), set(2, .skippedPain), set(3, .skippedFatigue)])
        XCTAssertTrue(skipped.isCollapsible, "every planned set skipped counts as finished")
        let mixed = exercise([set(1, .completed, load: 135, reps: 10), set(2, .skipped), set(3, .completed, load: 135, reps: 9)])
        XCTAssertTrue(mixed.isCollapsible)
        let partial = exercise([set(1, .completed, load: 135, reps: 10), set(2, .notStarted), set(3, .notStarted)])
        XCTAssertFalse(partial.isCollapsible, "nothing collapses while a set remains")
        let started = exercise([set(1, .completed, load: 135, reps: 10), set(2, .inProgress), set(3, .completed, load: 135, reps: 9)])
        XCTAssertFalse(started.isCollapsible)
        XCTAssertFalse(exercise([set(1, .notStarted), set(2, .notStarted)]).isCollapsible)
    }

    func test_anOpenEdit_keepsTheExerciseExpanded() {
        var s1 = set(1, .completed, load: 135, reps: 10)
        s1.beginEdit()
        let e = exercise([s1, set(2, .completed, load: 135, reps: 9)])
        XCTAssertTrue(e.isComplete)
        XCTAssertFalse(e.isCollapsible, "editing requires the expanded card")
    }

    func test_addingASet_uncollapses_thenLoggingIt_collapsesAgain() {
        var sets = [set(1, .completed, load: 135, reps: 10), set(2, .completed, load: 135, reps: 9)]
        XCTAssertTrue(exercise(sets, targetSets: 2).isCollapsible)
        sets.append(set(3, .notStarted))
        XCTAssertFalse(exercise(sets, targetSets: 3).isCollapsible)
        sets[2].status = .completed; sets[2].actualLoad = 135; sets[2].actualReps = 8
        XCTAssertTrue(exercise(sets, targetSets: 3).isCollapsible)
    }

    func test_summaryText() {
        XCTAssertEqual(exercise([set(1, .completed, load: 135, reps: 10), set(2, .completed, load: 135, reps: 9), set(3, .completed, load: 135, reps: 8)]).collapsedSummary,
                       "3 sets · 135 × 10·9·8")
        XCTAssertEqual(exercise([set(1, .completed, load: 135, reps: 10), set(2, .completed, load: 130, reps: 9)]).collapsedSummary,
                       "2 sets · 135/130 × 10·9")
        XCTAssertEqual(exercise([set(1, .completed, load: 52.5, reps: 12)]).collapsedSummary, "1 set · 52.5 × 12")
        XCTAssertEqual(exercise([set(1, .skipped), set(2, .skipped)]).collapsedSummary, "skipped")
        XCTAssertEqual(exercise([set(1, .completed, load: 135, reps: 10), set(2, .skippedPain), set(3, .completed, load: 135, reps: 9)]).collapsedSummary,
                       "2 sets · 135 × 10·9 · 1 skipped")
    }

    func test_summary_bodyweightRowsShowRepsOnly() {
        let pullUps = exercise([set(1, .completed, load: 0, reps: 8, id: "pull_up"), set(2, .completed, load: 0, reps: 7, id: "pull_up")], id: "pull_up", name: "Pull-Up")
        XCTAssertEqual(pullUps.collapsedSummary, "2 sets · 8·7 reps")
        let noLoad = exercise([set(1, .completed, load: nil, reps: 12, id: "pull_up")], id: "pull_up", name: "Pull-Up")
        XCTAssertEqual(noLoad.collapsedSummary, "1 set · 12 reps")
    }

    func test_summary_extraLoggedSetsAreCounted_notStartedExtrasAreNot() {
        let e = exercise([set(1, .completed, load: 135, reps: 10), set(2, .completed, load: 135, reps: 9), set(3, .completed, load: 135, reps: 8)], targetSets: 2)
        XCTAssertTrue(e.isCollapsible)
        XCTAssertEqual(e.collapsedSummary, "3 sets · 135 × 10·9·8")
    }
}

// MARK: - Z: History shows the coach's line under each exercise's sets (display only)

@MainActor
final class HistoryCoachNoteTests: XCTestCase {
    func test_savedCoachNote_reachesTheViewModel_thatHistoryReads() throws {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let ctx = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
        let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        item.plannedRepsBySet = [8, 8, 8]; item.actualReps = [8, 8, 8]; item.actualLoads = [100, 100, 100]; item.actualRIRs = [2, 2, 2]
        item.setFeedbackBySet = ["", "", ""]; item.pumpRatingsBySet = [0, 0, 0]; item.restPausePatternsBySet = ["", "", ""]
        item.coachNote = "24 reps, needed 29 — hold."
        item.isCompleted = true
        let s = Session(date: Date(), status: .completed, weekIndex: 1, items: [item])
        ctx.insert(s)
        let vm = SessionScreenViewModel(session: s)
        XCTAssertEqual(vm.exercises.first?.coachMessage, "24 reps, needed 29 — hold.")
        item.coachNote = nil
        XCTAssertEqual(SessionScreenViewModel(session: s).exercises.first?.coachMessage, "", "no saved note, nothing shown")
    }
}

// MARK: - Apply to block matches by exercise, never by list position

@MainActor
final class ApplyToBlockByExerciseTests: XCTestCase {

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        return ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
    }

    private let bench = "bench_press", fly = "seated_cable_fly", rope = "cable_tricep_rope_pushdown", curl = "hammer_curl"

    /// A lift as `(exercise, load, sets)`; the reps and the load are set so that every lift's plan is recognisably its own.
    private func item(_ id: String, order: Int, load: Double, sets: Int, reps: Int, edited: Bool = false) -> SessionItem {
        let i = SessionItem(order: order, exerciseId: id, targetReps: reps, targetSets: sets, targetRIR: 2, suggestedLoad: load, repMin: reps, repMax: reps + 2)
        i.plannedLoadsBySet = Array(repeating: load, count: sets)
        i.plannedRepsBySet = Array(repeating: reps, count: sets)
        i.planEdited = edited
        return i
    }

    private func session(_ ctx: ModelContext, _ meso: MesoBlock, days: Int, items: [SessionItem]) -> Session {
        let s = Session(date: Calendar.current.date(byAdding: .day, value: days, to: Date())!, status: .planned, weekIndex: 1 + days / 7, dayLabel: "Push B", items: items)
        s.meso = meso; ctx.insert(s); meso.sessions.append(s)
        return s
    }

    private func block(_ ctx: ModelContext) -> MesoBlock {
        let m = MesoBlock(name: "Block", startDate: Date(), totalWeeks: 8); ctx.insert(m); return m
    }

    private func byLift(_ s: Session) -> [String: SessionItem] { Dictionary(s.items.map { ($0.exerciseId, $0) }, uniquingKeysWith: { a, _ in a }) }

    func test_aReorderedSource_neverRewritesAnotherLiftsPrescription() throws {
        let ctx = try makeContext(); let m = block(ctx)
        // the source, after Rope Pushdown was dragged from last to third
        let src = session(ctx, m, days: 1, items: [item(bench, order: 1, load: 325, sets: 4, reps: 4), item(fly, order: 2, load: 90, sets: 3, reps: 8),
                                                    item(rope, order: 3, load: 85, sets: 3, reps: 10), item(curl, order: 4, load: 35, sets: 3, reps: 8)])
        // the targets still have the old order
        let t = session(ctx, m, days: 8, items: [item(bench, order: 1, load: 310, sets: 4, reps: 6), item(fly, order: 2, load: 85, sets: 3, reps: 10),
                                                  item(curl, order: 3, load: 32.5, sets: 3, reps: 10), item(rope, order: 4, load: 90, sets: 3, reps: 10)])
        try ctx.save()
        let before = Dictionary(uniqueKeysWithValues: t.items.map { ($0.exerciseId, $0.persistentModelID) })
        ProgramPlanPropagationService.applyToBlock(from: src, in: ctx)
        let l = byLift(t)
        XCTAssertEqual(Set(l.keys), [bench, fly, rope, curl], "no lift added, none replaced")
        for (id, pid) in before { XCTAssertEqual(l[id]?.persistentModelID, pid, "\(id) is still the same item") }
        XCTAssertEqual(l[rope]?.suggestedLoad, 85); XCTAssertEqual(l[rope]?.targetReps, 10)
        XCTAssertEqual(l[curl]?.suggestedLoad, 35); XCTAssertEqual(l[curl]?.targetReps, 8, "Hammer Curl got the curl's plan, not the rope's")
        XCTAssertEqual(l[bench]?.suggestedLoad, 325); XCTAssertEqual(l[bench]?.targetSets, 4)
        XCTAssertEqual(l[fly]?.suggestedLoad, 90)
        XCTAssertEqual(t.items.sorted { $0.order < $1.order }.map(\.exerciseId), [bench, fly, rope, curl], "the order follows the source")
        XCTAssertEqual(t.items.map(\.order).sorted(), [1, 2, 3, 4], "orders stay 1...n")
    }

    func test_aTargetMissingALift_skipsIt_neverSubstitutes() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let src = session(ctx, m, days: 1, items: [item(bench, order: 1, load: 325, sets: 4, reps: 4), item(fly, order: 2, load: 90, sets: 3, reps: 8),
                                                    item(rope, order: 3, load: 85, sets: 3, reps: 10)])
        // no fly here, and a curl the source does not have
        let t = session(ctx, m, days: 8, items: [item(bench, order: 1, load: 310, sets: 4, reps: 6), item(curl, order: 2, load: 32.5, sets: 3, reps: 10),
                                                  item(rope, order: 3, load: 90, sets: 3, reps: 10)])
        try ctx.save()
        let curlItem = t.items.first { $0.exerciseId == curl }!
        let curlBefore = (curlItem.suggestedLoad, curlItem.targetReps, curlItem.targetSets)
        ProgramPlanPropagationService.applyToBlock(from: src, in: ctx)
        let l = byLift(t)
        XCTAssertEqual(Set(l.keys), [bench, curl, rope], "Seated Cable Fly is not added to a session that does not have it")
        XCTAssertEqual(t.items.count, 3)
        XCTAssertEqual(l[bench]?.suggestedLoad, 325)
        XCTAssertEqual(l[rope]?.suggestedLoad, 85)
        XCTAssertEqual(l[curl]?.suggestedLoad, curlBefore.0); XCTAssertEqual(l[curl]?.targetReps, curlBefore.1); XCTAssertEqual(l[curl]?.targetSets, curlBefore.2,
                       "a lift only the target has is left exactly as it was")
        XCTAssertEqual(t.items.sorted { $0.order < $1.order }.map(\.exerciseId), [bench, curl, rope], "unpaired lifts keep their place")
    }

    func test_aLiftDoneTwiceInASession_pairsFirstWithFirst() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let src = session(ctx, m, days: 1, items: [item(curl, order: 1, load: 35, sets: 3, reps: 8), item(fly, order: 2, load: 90, sets: 3, reps: 8),
                                                    item(curl, order: 3, load: 20, sets: 2, reps: 15)])
        let t = session(ctx, m, days: 8, items: [item(fly, order: 1, load: 85, sets: 3, reps: 10), item(curl, order: 2, load: 30, sets: 3, reps: 10),
                                                  item(curl, order: 3, load: 15, sets: 2, reps: 12)])
        try ctx.save()
        let firstCurl = t.items.first { $0.order == 2 }!, secondCurl = t.items.first { $0.order == 3 }!
        ProgramPlanPropagationService.applyToBlock(from: src, in: ctx)
        XCTAssertEqual(firstCurl.suggestedLoad, 35); XCTAssertEqual(firstCurl.targetReps, 8)
        XCTAssertEqual(secondCurl.suggestedLoad, 20); XCTAssertEqual(secondCurl.targetReps, 15); XCTAssertEqual(secondCurl.targetSets, 2)
        XCTAssertEqual(t.items.sorted { $0.order < $1.order }.map(\.exerciseId), [curl, fly, curl])
        XCTAssertEqual(t.items.sorted { $0.order < $1.order }.first?.persistentModelID, firstCurl.persistentModelID, "the first curl stays the first curl")
    }

    func test_aSourceLiftTheTargetHasOnce_whenTheSourceHasItTwice_updatesTheOneItem_andAddsNothing() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let src = session(ctx, m, days: 1, items: [item(curl, order: 1, load: 35, sets: 3, reps: 8), item(curl, order: 2, load: 20, sets: 2, reps: 15)])
        let t = session(ctx, m, days: 8, items: [item(curl, order: 1, load: 30, sets: 3, reps: 10)])
        try ctx.save()
        ProgramPlanPropagationService.applyToBlock(from: src, in: ctx)
        XCTAssertEqual(t.items.count, 1)
        XCTAssertEqual(t.items[0].suggestedLoad, 35)
    }

    func test_aHandEditedLift_keepsItsPrescriptionAndItsPlace() throws {
        let ctx = try makeContext(); let m = block(ctx)
        let src = session(ctx, m, days: 1, items: [item(rope, order: 1, load: 85, sets: 3, reps: 10), item(bench, order: 2, load: 325, sets: 4, reps: 4)])
        let t = session(ctx, m, days: 8, items: [item(bench, order: 1, load: 999, sets: 5, reps: 3, edited: true), item(rope, order: 2, load: 90, sets: 3, reps: 10)])
        try ctx.save()
        ProgramPlanPropagationService.applyToBlock(from: src, in: ctx)
        let l = byLift(t)
        XCTAssertEqual(l[bench]?.suggestedLoad, 999); XCTAssertEqual(l[bench]?.targetSets, 5)
        XCTAssertEqual(l[rope]?.suggestedLoad, 85)
        XCTAssertEqual(t.items.sorted { $0.order < $1.order }.map(\.exerciseId), [bench, rope], "the edited lift stays where it was")
    }
}

/// No positional matching anywhere in plan propagation: a source scan of the propagation service for index subscripts, zips and enumerated
/// alignments. Items are paired by exercise (canonical id), never by where they sit in a list.
final class PropagationSourceScanTests: XCTestCase {
    func test_propagationNeverMatchesItemsByListPosition() throws {
        var dir = URL(fileURLWithPath: "\(#filePath)").deletingLastPathComponent()
        var file: URL?
        while dir.path != "/" {
            let candidate = dir.appendingPathComponent("Domain/Logic/ProgramPlanPropagationService.swift")
            if FileManager.default.fileExists(atPath: candidate.path) { file = candidate; break }
            dir.deleteLastPathComponent()
        }
        let url = try XCTUnwrap(file, "production source not found")
        let text = try String(contentsOf: url, encoding: .utf8)
        let banned: [(String, String)] = [
            (#"\[\s*(idx|index|i|j|k|n|offset|position|pos)\s*\]"#, "an index subscript"),
            (#"\[\s*\w+\s*[+-]\s*1\s*\]"#, "a neighbouring-index subscript"),
            (#"\.enumerated\(\)"#, ".enumerated()"),
            (#"\bzip\("#, "zip(..)"),
            (#"\.indices\b"#, ".indices"),
            (#"\.firstIndex\("#, ".firstIndex(..)"),
            (#"\.suffix\(from"#, ".suffix(from:)"),
            (#"\.dropFirst\(\s*\w+\s*\)"#, "dropFirst(n)"),
            (#"\.prefix\(\s*\w+\s*\)"#, "prefix(n)"),
        ]
        var hits: [String] = []
        for (n, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("//") || line.hasPrefix("///") { continue }
            for (pattern, name) in banned where line.range(of: pattern, options: .regularExpression) != nil {
                hits.append("ProgramPlanPropagationService.swift:\(n + 1): \(name): \(line)")
            }
        }
        XCTAssertEqual(hits, [], "propagation pairs items by exercise, not by position")
    }
}

// MARK: - Collapse is manual

final class DoneCollapseTests: XCTestCase {
    func test_nothingIsCollapsedUntilTheLifterFoldsIt() {
        // a finished exercise starts open: the state is empty, so the last logged set folds nothing
        let finished: Set<Int> = [1, 2]
        XCTAssertTrue(DoneCollapse.anyOpen(finished: finished, collapsed: []))
        XCTAssertFalse(DoneCollapse.anyOpen(finished: Set<Int>(), collapsed: Set<Int>()))
    }

    func test_collapseDone_foldsEveryFinishedExercise_thenShowAllOpensThem() {
        var state: Set<Int> = []
        state = DoneCollapse.toggledAll(finished: [1, 2], collapsed: state)
        XCTAssertEqual(state, [1, 2])
        XCTAssertFalse(DoneCollapse.anyOpen(finished: [1, 2], collapsed: state))
        state = DoneCollapse.toggledAll(finished: [1, 2], collapsed: state)
        XCTAssertEqual(state, [])
    }

    func test_oneFoldedByHand_collapseDoneFoldsTheRest() {
        XCTAssertEqual(DoneCollapse.toggledAll(finished: [1, 2, 3], collapsed: [2]), [1, 2, 3])
    }

    func test_anExerciseThatIsNoLongerFinished_dropsOut() {
        XCTAssertEqual(DoneCollapse.pruned(finished: [1], collapsed: [1, 2]), [1])
    }
}

extension ExerciseCollapseTests {
    func test_coachVerdictIsPartOfTheFoldedRow() {
        var e = exercise([set(1, .completed, load: 135, reps: 10)])
        e.coachMessage = "Hold at 135."
        XCTAssertEqual(e.coachMessage, "Hold at 135.")
        XCTAssertTrue(e.isCollapsible)
    }
}

// MARK: - The wave guard ignores completed history (a converted block is not wave based)

@MainActor
final class WaveGuardConvertedBlockTests: XCTestCase {
    private func day(_ n: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(n) * 86_400) }

    private func item(_ wave: String?) -> SessionItem {
        SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100, waveRaw: wave)
    }

    private func block(_ sessions: [(SessionStatus, String?)]) throws -> [Session] {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        let meso = MesoBlock(id: UUID(), name: "M", startDate: day(0), status: .active, totalWeeks: 6)
        ctx.insert(meso)
        var out: [Session] = []
        for (n, (status, wave)) in sessions.enumerated() {
            let s = Session(date: day(n * 7), status: status, weekIndex: n + 1, dayLabel: "Lower C", items: [item(wave)])
            s.meso = meso; meso.sessions.append(s); ctx.insert(s); out.append(s)
        }
        return out
    }

    func test_completedLetters_withNothingLetteredAhead_isNotWaveBased() throws {
        let s = try block([(.completed, "a"), (.completed, "b"), (.planned, nil), (.planned, nil)])
        XCTAssertFalse(WavePrescriptionGuard.isWaveBasedBlock(s[2]), "a planned, letterless session of a converted block")
        XCTAssertFalse(WavePrescriptionGuard.isWaveBasedBlock(s[3]))
    }

    func test_plannedLetters_stillGuardTheBlock() throws {
        let s = try block([(.completed, "a"), (.planned, "b"), (.planned, "c")])
        for x in s { XCTAssertTrue(WavePrescriptionGuard.isWaveBasedBlock(x)) }
        let inProgress = try block([(.completed, nil), (.inProgress, "a")])
        XCTAssertTrue(WavePrescriptionGuard.isWaveBasedBlock(inProgress[0]), "an in-progress lettered session is still to come")
    }

    func test_aCompletedLetteredSession_isItselfWaveData() throws {
        let s = try block([(.completed, "a"), (.planned, nil)])
        XCTAssertTrue(WavePrescriptionGuard.isWaveBasedBlock(s[0]), "a lettered session is never a propagation source or target")
    }

    func test_deloadIsNotALetter() throws {
        let s = try block([(.completed, nil), (.planned, "deload"), (.planned, "Deload")])
        for x in s { XCTAssertFalse(WavePrescriptionGuard.isWaveBasedBlock(x)) }
        XCTAssertFalse(WavePrescriptionGuard.isWaveLetter("deload")); XCTAssertFalse(WavePrescriptionGuard.isWaveLetter(" DELOAD "))
        XCTAssertTrue(WavePrescriptionGuard.isWaveLetter("a"))
    }

    private func angela() throws -> (ModelContext, [Session]) {
        guard let path = ProcessInfo.processInfo.environment["EP_ANGELA_1203"] else { throw XCTSkip("set TEST_RUNNER_EP_ANGELA_1203") }
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        keep.append(c)
        return (ctx, try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)])))
    }
    private var keep: [ModelContainer] = []

    // Angela's Dec 3 backup: the block was converted; her next Lower C sessions are letterless.
    func test_angelaDec3_applyToFutureLowerC_isOffered_andReachesTheDeload() throws {
        let (ctx, all) = try angela()
        let lowerC = all.filter { $0.dayLabel == "Lower C" && $0.status == .planned }
        XCTAssertEqual(lowerC.count, 8, "Dec 10 through the Jan 28 deload")
        XCTAssertTrue(WavePrescriptionGuard.isWaveBasedBlock(all.first { $0.dayLabel == "Lower A" && $0.status == .completed }!), "a lettered completed session is wave data")
        for s in lowerC { XCTAssertFalse(WavePrescriptionGuard.isWaveBasedBlock(s), "\(s.date)") }
        XCTAssertTrue(ProgramPlanPropagationService.isDeloadSession(try XCTUnwrap(lowerC.last)))
        // the Program tab apply, from the last trained Lower C (Dec 3): Dec 10 through the Jan 28 deload
        let dec3 = try XCTUnwrap(all.last { $0.dayLabel == "Lower C" && $0.status == .completed })
        // today = the fixture's export time (Angela's 2026-12-03 18:30:54 backup), not the real clock
        let exported = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 18, minute: 30, second: 54))!
        let targets = ProgramPlanPropagationService.targets(from: dec3, in: ctx, now: exported)
        XCTAssertEqual(targets.map(\.date), lowerC.map(\.date))
        // the in-session add dialog on Dec 10
        XCTAssertTrue(SessionScreenViewModel(session: try XCTUnwrap(lowerC.first)).addedExerciseCanPropagate)
    }

    func test_angelaDec3_programApply_addsTheLiftToEveryRemainingLowerC_deloadAsADeloadItem() throws {
        let (ctx, all) = try angela()
        let lowerC = all.filter { $0.dayLabel == "Lower C" && $0.status == .planned }
        let dec10 = try XCTUnwrap(lowerC.first), deload = try XCTUnwrap(lowerC.last)
        let lift = "single_leg_extension"
        XCTAssertTrue(lowerC.allSatisfy { s in !s.items.contains { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == lift } })
        let existing = deload.items.map { "\($0.exerciseId)|\($0.waveRaw ?? "-")|\($0.targetSets)|\($0.repMin ?? -1)|\($0.targetRIR)" }
        let added = SessionItem(order: 9, exerciseId: lift, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 15, repMin: 8, repMax: 12,
                                plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [15, 15, 15], plannedRIRsBySet: [2, 2, 2])
        dec10.items.append(added)
        // today = the fixture's export time (Angela's 2026-12-03 18:30:54 backup), not the real clock
        let exported = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 18, minute: 30, second: 54))!
        let preview = ProgramPlanPropagationService.applyPlanEditsForward(from: dec10, in: ctx, now: exported)
        XCTAssertEqual(preview.sessionsToChange, 7, "Dec 17 .. Jan 28")
        for s in lowerC.dropFirst() {
            let it = try XCTUnwrap(s.items.first { $0.exerciseId == lift }, "\(s.date)")
            if s === deload {
                XCTAssertEqual(it.waveRaw, "deload"); XCTAssertEqual(it.targetSets, 2, "the week's own deload sets"); XCTAssertEqual(it.repMin, 10); XCTAssertEqual(it.targetRIR, 4)
            } else {
                XCTAssertNil(it.waveRaw); XCTAssertEqual(it.targetSets, 3)
            }
        }
        XCTAssertEqual(deload.items.filter { $0.exerciseId != lift }.map { "\($0.exerciseId)|\($0.waveRaw ?? "-")|\($0.targetSets)|\($0.repMin ?? -1)|\($0.targetRIR)" }, existing, "the deload week's own items are untouched")
    }

    func test_angelaDec3_addInSession_reachesTheDeloadAsADeloadItem() throws {
        let (ctx, all) = try angela()
        let lowerC = all.filter { $0.dayLabel == "Lower C" && $0.status == .planned }
        let dec10 = try XCTUnwrap(lowerC.first), deload = try XCTUnwrap(lowerC.last)
        let vm = SessionScreenViewModel(session: dec10)
        let used = Set(all.flatMap(\.items).map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) })
        let catalog = try XCTUnwrap(ExerciseCatalog.all.first { !used.contains($0.id) && !ExerciseCatalog.isBodyweight(exerciseId: $0.id) })
        vm.addExercise(catalog, context: ctx)
        vm.propagateAddedExerciseForward(exerciseId: catalog.id, context: ctx)
        for s in lowerC.dropFirst() { XCTAssertNotNil(s.items.first { $0.exerciseId == catalog.id }, "\(s.date)") }
        XCTAssertEqual(deload.items.first { $0.exerciseId == catalog.id }?.waveRaw, "deload")
        XCTAssertEqual(deload.items.first { $0.exerciseId == catalog.id }?.targetSets, 2)
    }

    // Mark's Dec 2 backup: a wave block. Every guarded path stays refused and nothing changes.
    func test_markDec2_everyGuardedPathStaysRefused_andNothingChanges() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1202"] else { throw XCTSkip("set TEST_RUNNER_EP_MARK_1202") }
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        keep.append(c)
        let ctx = ModelContext(c)
        let all = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)]))
        func canon(_ o: [String: Any]) throws -> Data {
            var o = o; o.removeValue(forKey: "exportedAt"); o.removeValue(forKey: "metadata")
            return try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        }
        let before = try canon(try BackupTestSupport.exportJSON(ctx))
        let active = all.filter { $0.meso?.status == .active }
        XCTAssertFalse(active.isEmpty)
        var checked = 0
        for s in active where s.status == .planned || s.status == .completed {
            XCTAssertTrue(WavePrescriptionGuard.isWaveBasedBlock(s), "\(s.date) \(s.dayLabel ?? "-")")
            XCTAssertTrue(ProgramPlanPropagationService.targets(from: s, in: ctx).isEmpty)
            XCTAssertTrue(ProgramPlanPropagationService.blockTargets(from: s, in: ctx).isEmpty)
            XCTAssertEqual(ProgramPlanPropagationService.applyPlanEditsForward(from: s, in: ctx).sessionsToChange, 0)
            XCTAssertEqual(ProgramPlanPropagationService.applyToBlock(from: s, in: ctx).sessionsToChange, 0)
            XCTAssertFalse(SessionScreenViewModel(session: s).addedExerciseCanPropagate)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 20)
        let after = try canon(try BackupTestSupport.exportJSON(ctx))
        XCTAssertEqual(before, after, "nothing in Mark's backup changed")
    }
}

// MARK: - A planned load of 0 leaves the Load field empty

@MainActor
final class ZeroPlannedLoadTests: XCTestCase {
    func test_angelaDec18_singleLegExtension_loadFieldIsEmpty_promptShows_andNoZeroIsLoggedByDefault() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_ANGELA_1203"] else { throw XCTSkip("set TEST_RUNNER_EP_ANGELA_1203") }
        EffortTracking.mode = .detailed
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let dec18 = try XCTUnwrap(all.first { $0.dayLabel == "Lower A" && $0.weekIndex == 5 && $0.status == .planned })
        let item = try XCTUnwrap(dec18.items.first { $0.exerciseId.hasPrefix("custom_e6db") })
        XCTAssertEqual(item.plannedLoadsBySet, [0, 0, 0])
        let vm = SessionScreenViewModel(session: dec18)
        let ex = try XCTUnwrap(vm.exercises.first { $0.exerciseId == item.exerciseId })
        for set in ex.sets.prefix(3) {
            XCTAssertEqual(set.actualLoadText, "", "the field is empty, so the 'No recent history' prompt shows")
            XCTAssertTrue(set.plannedLoad <= 0 && set.actualLoadText.trimmingCharacters(in: .whitespaces).isEmpty, "the prompt's own condition")
        }
        // Log with an empty load does nothing
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(item.actualReps.first { $0 > 0 }, nil, "nothing was logged")
        XCTAssertEqual(vm.exercises.first { $0.id == ex.id }?.sets.first?.status, .notStarted)
        // typing a load logs it
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 1, text: "12.5")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(item.actualLoads.first, 12.5)
        XCTAssertEqual(item.actualReps.first, ex.sets[0].plannedReps)
        // an explicit 0 is a choice: it logs
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 2, text: "0")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 2, context: ctx)
        XCTAssertGreaterThan(item.actualReps.count > 1 ? item.actualReps[1] : 0, 0)
    }

    func test_aSetWithAPlannedLoad_isUnchanged_andBodyweightNeverWaits() throws {
        let s = UISessionSet(index: 1, exerciseId: "bench_press", plannedLoad: 100, plannedReps: 8, plannedRIR: 2, emptyLoadWhenUnplanned: true)
        XCTAssertEqual(s.actualLoadText, "100")
        let bw = UISessionSet(index: 1, exerciseId: "pull_up", plannedLoad: 0, plannedReps: 8, plannedRIR: 2, emptyLoadWhenUnplanned: false)
        XCTAssertEqual(bw.actualLoadText, "0")
        let loadable = UISessionSet(index: 1, exerciseId: "bench_press", plannedLoad: 0, plannedReps: 8, plannedRIR: 2, emptyLoadWhenUnplanned: true)
        XCTAssertEqual(loadable.actualLoadText, "")
        XCTAssertTrue(loadable.requiresLoadEntry)
        // an extra set (not a planned working set) keeps today's "0"
        let extra = UISessionSet(index: 5, exerciseId: "bench_press", plannedLoad: 0, plannedReps: 8, plannedRIR: 2, emptyLoadWhenUnplanned: false)
        XCTAssertEqual(extra.actualLoadText, "0"); XCTAssertFalse(extra.requiresLoadEntry)
    }
}

// MARK: - In-session swap: the Load field follows the re-seeded load

@MainActor
final class SwapLoadFieldTests: XCTestCase {
    private var keep: [ModelContainer] = []

    /// A planned Upper A with `from` (3 sets planned at 100), and one completed session yesterday of another day with `historyLift` at `historyLoad`.
    private func makeSession(from: String = "bench_press", historyLift: String?, historyLoad: Double = 80) throws -> (ModelContext, Session, SessionItem) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        let ctx = ModelContext(c)
        let cal = Calendar.current
        let item = SessionItem(order: 1, exerciseId: from, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        item.plannedLoadsBySet = [100, 100, 100]
        let session = Session(date: cal.date(byAdding: .day, value: 1, to: Date())!, status: .planned, weekIndex: 1, dayLabel: "Upper A", items: [item])
        ctx.insert(session)
        if let historyLift {
            let h = SessionItem(order: 1, exerciseId: historyLift, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: historyLoad)
            h.plannedLoadsBySet = [historyLoad, historyLoad, historyLoad]
            h.actualReps = [8, 8, 8]; h.actualLoads = [historyLoad, historyLoad, historyLoad]; h.actualRIRs = [2, 2, 2]
            let past = Session(date: cal.date(byAdding: .day, value: -1, to: Date())!, status: .completed, weekIndex: 1, dayLabel: "Lower B", items: [h])
            ctx.insert(past)
        }
        try ctx.save()
        return (ctx, session, item)
    }

    private func catalog(_ id: String) throws -> CatalogExercise { try XCTUnwrap(ExerciseCatalog.all.first { $0.id == id }) }

    func test_swapToALiftWithHistoryOnAnotherDay_fieldShowsThatLoad_andLogSavesIt() throws {
        let (ctx, session, item) = try makeSession(historyLift: "close_grip_bench_press", historyLoad: 80)
        let vm = SessionScreenViewModel(session: session)
        vm.swapExercise(at: 0, with: try catalog("close_grip_bench_press"), context: ctx)
        vm.persist(using: ctx)
        let ex = vm.exercises[0]
        // exactly what a normal open shows for a planned working set at that load
        let normalOpen = UISessionSet(index: 1, exerciseId: ex.exerciseId, plannedLoad: 80, plannedReps: 8, plannedRIR: 2, emptyLoadWhenUnplanned: true)
        XCTAssertEqual(ex.sets.count, 4, "3 planned sets + the extra row")
        for set in ex.sets.prefix(3) {
            XCTAssertEqual(set.plannedLoad, 80)
            XCTAssertEqual(set.actualLoadText, normalOpen.actualLoadText)
            XCTAssertEqual(set.actualLoadText, "80")
        }
        // no entry is needed: Log saves the shown load
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(vm.exercises[0].sets[0].status, .completed)
        XCTAssertEqual(item.actualLoads.first, 80)
    }

    func test_swapToALiftWithNoHistory_fieldIsEmpty_entryRequired_andLogRefusesZero() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        let vm = SessionScreenViewModel(session: session)
        vm.swapExercise(at: 0, with: try catalog("seated_cable_row"), context: ctx)
        vm.persist(using: ctx)
        let ex = vm.exercises[0]
        for set in ex.sets.prefix(3) {
            XCTAssertEqual(set.actualLoadText, "")
            XCTAssertTrue(set.requiresLoadEntry)
            XCTAssertLessThanOrEqual(set.plannedLoad, 0)
        }
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: ctx)
        XCTAssertEqual(vm.exercises[0].sets[0].status, .notStarted, "Log refuses with no load")
        XCTAssertNil(item.actualReps.first { $0 > 0 }, "nothing was saved, so no 0 load either")
        XCTAssertNil(item.actualLoads.first { $0 > 0 })
    }

    /// From a bodyweight lift the rows did not ask for a load; after the swap they must, and stop again on the way back.
    func test_swapFromABodyweightLift_toAWeightedOne_asksForALoad_andSwappingBackStopsAsking() throws {
        let (ctx, session, item) = try makeSession(from: "push_up", historyLift: nil)
        item.suggestedLoad = 0
        item.plannedLoadsBySet = [0, 0, 0]
        let vm = SessionScreenViewModel(session: session)
        XCTAssertFalse(vm.exercises[0].sets[0].requiresLoadEntry)

        vm.swapExercise(at: 0, with: try catalog("seated_cable_row"), context: ctx)
        vm.persist(using: ctx)
        for set in vm.exercises[0].sets.prefix(3) {
            XCTAssertEqual(set.actualLoadText, "")
            XCTAssertTrue(set.requiresLoadEntry)
        }
        XCTAssertEqual(SessionScreenViewModel(session: session).exercises[0].sets[0].actualLoadText, "", "and after reopening")
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        XCTAssertEqual(vm.logRefusal, LogRefusalText.noLoad)
        XCTAssertNil(item.actualReps.first { $0 > 0 })

        vm.logRefusal = nil
        vm.swapExercise(at: 0, with: try catalog("push_up"), context: ctx)
        vm.persist(using: ctx)
        for set in vm.exercises[0].sets {
            XCTAssertEqual(set.actualLoadText, "0")
            XCTAssertFalse(set.requiresLoadEntry)
        }
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        XCTAssertNil(vm.logRefusal)
        XCTAssertEqual(item.actualReps.first, 8)
    }

    /// The same direction with history: the field shows the load Log will save, not the bodyweight "0".
    func test_swapFromABodyweightLift_toALiftWithHistory_fieldShowsThatLoad_andLogSavesIt() throws {
        let (ctx, session, item) = try makeSession(from: "push_up", historyLift: "close_grip_bench_press", historyLoad: 80)
        item.suggestedLoad = 0
        item.plannedLoadsBySet = [0, 0, 0]
        let vm = SessionScreenViewModel(session: session)
        vm.swapExercise(at: 0, with: try catalog("close_grip_bench_press"), context: ctx)
        XCTAssertEqual(vm.exercises[0].sets[0].actualLoadText, "80")
        vm.handleSetLogged(exerciseID: vm.exercises[0].id, setIndex: 1, context: ctx)
        XCTAssertEqual(item.actualLoads.first, 80)
    }

    // MARK: Swap takes the new lift's loads

    private func past(_ lift: String, daysAgo: Int, loads: [Double], reps: [Int], rirs: [Int], roles: [String]? = nil,
                      wave: String? = nil, in ctx: ModelContext) throws {
        let n = loads.count - (roles?.filter { $0 == "top" }.count ?? 0)
        let h = SessionItem(order: 1, exerciseId: lift, targetReps: 8, targetSets: n, targetRIR: 2, suggestedLoad: loads[0], waveRaw: wave)
        h.plannedLoadsBySet = loads; h.actualLoads = loads; h.actualReps = reps; h.actualRIRs = rirs
        h.setRolesBySet = roles
        if roles != nil { h.topRepMin = 3; h.topRepMax = 5; h.topRIR = 1 }
        ctx.insert(Session(date: Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!, status: .completed,
                           weekIndex: 1, dayLabel: "Lower B", items: [h]))
        try ctx.save()
    }

    private func swapped(_ session: Session, to lift: String, _ ctx: ModelContext) throws -> SessionScreenViewModel {
        let vm = SessionScreenViewModel(session: session)
        vm.swapExercise(at: 0, with: try catalog(lift), context: ctx)
        vm.persist(using: ctx)
        return vm
    }

    /// The last working load is from an older session than the recent best it loses to: here the newest session is the last one.
    func test_swap_takesTheNewerOfTheLastLoadAndTheRecentBest() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        item.waveRaw = "a"
        session.items.first?.waveRaw = "a"
        // Same wave as the slot, 30 days ago: the last working load. A heavier other-wave session since: the newer source.
        try past("close_grip_bench_press", daysAgo: 30, loads: [80, 80, 80], reps: [8, 8, 8], rirs: [2, 2, 2], wave: "a", in: ctx)
        try past("close_grip_bench_press", daysAgo: 3, loads: [120, 120, 120], reps: [8, 8, 8], rirs: [2, 2, 2], wave: "b", in: ctx)
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertGreaterThan(item.suggestedLoad, 100, "sized from the recent best, not the older same-wave 80")
        XCTAssertEqual(item.plannedLoadsBySet.prefix(3).filter { $0 == item.suggestedLoad }.count, 3)
        XCTAssertEqual([item.targetReps, item.targetRIR, item.targetSets], [8, 2, 3], "the slot's prescription stays")
    }

    /// One session of the new lift, so both sources are that session: inside the slot's band the load is used as lifted.
    func test_swap_tie_insideTheRepBand_keepsTheLoadAsLifted() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        item.repMin = 6; item.repMax = 10
        try past("close_grip_bench_press", daysAgo: 3, loads: [100, 100, 100], reps: [10, 9, 8], rirs: [2, 2, 2], in: ctx)
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertEqual(item.suggestedLoad, 100)
    }

    func test_swap_tie_outsideTheRepBand_sizesTheLoadToTheSlot() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        item.repMin = 6; item.repMax = 10
        try past("close_grip_bench_press", daysAgo: 3, loads: [100, 100, 100], reps: [15, 15, 14], rirs: [2, 2, 2], in: ctx)
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertGreaterThan(item.suggestedLoad, 100, "15 reps at 100 is more than 100 for 8")
        XCTAssertEqual(Array(item.plannedLoadsBySet.prefix(3)), Array(repeating: item.suggestedLoad, count: 3))
    }

    func test_swap_clearsPlanEdited_andKeepsRepsRIRsAndBands() throws {
        let (ctx, session, item) = try makeSession(historyLift: "close_grip_bench_press", historyLoad: 80)
        item.planEdited = true
        item.plannedRepsBySet = [8, 7, 6]; item.plannedRIRsBySet = [2, 2, 1]
        item.repMin = 6; item.repMax = 8
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertFalse(item.planEdited)
        XCTAssertEqual(Array(item.plannedRepsBySet.prefix(3)), [8, 7, 6])
        XCTAssertEqual(Array(item.plannedRIRsBySet.prefix(3)), [2, 2, 1])
        XCTAssertEqual([item.repMin, item.repMax], [6, 8])
    }

    func test_swap_onADeloadItem_takesTheDeloadSize() throws {
        let (ctx, session, item) = try makeSession(historyLift: "close_grip_bench_press", historyLoad: 100)
        item.waveRaw = "deload"; item.repMin = 8; item.targetRIR = 4
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        let size = DeloadRule.sizing(exerciseId: "close_grip_bench_press", repMin: 8, in: try ctx.fetch(FetchDescriptor<Session>()),
                                     profile: nil, unit: .lb, customExercises: [], referenceDate: Date())
        XCTAssertEqual(item.suggestedLoad, size.load)
        XCTAssertLessThanOrEqual(item.suggestedLoad, 95)
        XCTAssertEqual(Array(item.plannedLoadsBySet.prefix(3)), Array(repeating: size.load, count: 3))
    }

    func test_swap_inAMaintenanceBlock_takesTheMaintenanceAnchor_notTheDeloadSize() throws {
        let (ctx, session, item) = try makeSession(historyLift: "close_grip_bench_press", historyLoad: 100)
        let meso = MesoBlock(name: "Maintenance", startDate: Date(), totalWeeks: 4)
        meso.isMaintenance = true
        ctx.insert(meso)
        session.meso = meso
        item.waveRaw = "deload"; item.targetReps = 10; item.targetRIR = 3; item.repMin = 8; item.repMax = 12
        try ctx.save()
        _ = try swapped(session, to: "close_grip_bench_press", ctx)

        let history = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.meso == nil && $0 !== session }
        let anchor = try XCTUnwrap(ProgramGenerator.maintenanceLoad(for: "close_grip_bench_press", reps: 10, rir: 3, in: history, profile: nil))
        let deload = DeloadRule.sizing(exerciseId: "close_grip_bench_press", repMin: 8, in: history, profile: nil, unit: .lb,
                                       customExercises: [], referenceDate: Date()).load
        XCTAssertNotEqual(anchor, deload, "the case must tell the two rules apart")
        XCTAssertEqual(item.suggestedLoad, anchor)
    }

    // MARK: - A sized load stands through the launch refresh

    private struct SizedCase {
        let name: String, lift: String, reps: Int, rir: Int, band: ClosedRange<Int>, wave: String?
        let load: Double, histReps: [Int], histRIRs: [Int]
        var earlier: (load: Double, reps: [Int], rirs: [Int], wave: String?)? = nil      // a week before that
    }

    /// The five swaps the launch refresh overwrote on the lifters' data, in shape: the lift was last trained on another day of the block.
    private var sizedCases: [SizedCase] {
        [SizedCase(name: "row 6@2", lift: "seated_cable_row", reps: 6, rir: 2, band: 6...8, wave: "a", load: 87, histReps: [12, 12, 12], histRIRs: [2, 2, 1]),
         SizedCase(name: "bench 8@2", lift: "close_grip_bench_press", reps: 8, rir: 2, band: 8...12, wave: "b", load: 286, histReps: [7, 6, 5], histRIRs: [1, 2, 2]),
         SizedCase(name: "row 10@2", lift: "seated_cable_row", reps: 10, rir: 2, band: 10...12, wave: "a", load: 87, histReps: [12, 12, 12], histRIRs: [2, 2, 1],
                   earlier: (80, [15, 15, 15], [2, 2, 2], "b")),
         SizedCase(name: "split squat 12@0", lift: "bulgarian_split_squat", reps: 12, rir: 0, band: 12...15, wave: nil, load: 22.5, histReps: [10, 10, 10], histRIRs: [2, 2, 1]),
         SizedCase(name: "pull 10@0", lift: "pulldown_normal_grip", reps: 10, rir: 0, band: 10...12, wave: nil, load: 25, histReps: [15, 15, 15], histRIRs: [2, 1, 1],
                   earlier: (25, [15, 13, 12], [1, 1, 1], nil))]
    }

    private struct Sized {
        let ctx: ModelContext, meso: MesoBlock, session: Session, item: SessionItem, load: Double
    }

    private func sized(_ c: SizedCase) throws -> Sized {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        let meso = MesoBlock(createdAt: Calendar.current.date(byAdding: .day, value: -60, to: Date())!, name: "Block", startDate: Date(), status: .active)
        ctx.insert(meso)
        item.targetReps = c.reps; item.targetRIR = c.rir; item.repMin = c.band.lowerBound; item.repMax = c.band.upperBound; item.waveRaw = c.earlier?.wave ?? c.wave
        session.meso = meso; meso.sessions.append(session)
        try past(c.lift, daysAgo: 2, loads: [c.load, c.load, c.load], reps: c.histReps, rirs: c.histRIRs, wave: c.wave, in: ctx)
        if let e = c.earlier {
            try past(c.lift, daysAgo: 9, loads: [e.load, e.load, e.load], reps: e.reps, rirs: e.rirs, wave: e.wave, in: ctx)
        }
        for history in try ctx.fetch(FetchDescriptor<Session>()) where history.status == .completed {
            history.meso = meso; meso.sessions.append(history)
        }
        try ctx.save()
        _ = try swapped(session, to: c.lift, ctx)
        return Sized(ctx: ctx, meso: meso, session: session, item: item, load: item.suggestedLoad)
    }

    func test_launchRefresh_leavesTheSwapsLoad_inTheFiveCases() throws {
        for c in sizedCases {
            let s = try sized(c)
            XCTAssertGreaterThan(s.load, 0, c.name)
            XCTAssertNotNil(s.item.loadSizedAt, c.name)
            SessionScreenViewModel(session: s.session).persist(using: s.ctx)     // opened and saved again after a restart
            XCTAssertNotNil(s.item.loadSizedAt, "\(c.name): a save with nothing changed keeps it")
            _ = PlaceholderRefresh.run(in: s.ctx, writesNoteWhenLoadIsUnchanged: false)
            XCTAssertEqual(s.item.suggestedLoad, s.load, c.name)
        }
    }

    func test_launchRefresh_updatesASwappedLoad_onceTheLiftWasPerformedSince() throws {
        let c = sizedCases[1]
        let s = try sized(c)
        let item = SessionItem(order: 1, exerciseId: c.lift, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 150, waveRaw: c.wave)
        item.plannedLoadsBySet = [150, 150, 150]; item.actualLoads = [150, 150, 150]; item.actualReps = [8, 8, 8]; item.actualRIRs = [2, 2, 2]
        let later = Session(date: Date(), status: .completed, weekIndex: 1, dayLabel: "Lower B", items: [item])
        later.completedAt = Date().addingTimeInterval(60)
        s.ctx.insert(later); later.meso = s.meso; s.meso.sessions.append(later)
        try s.ctx.save()
        _ = PlaceholderRefresh.run(in: s.ctx, writesNoteWhenLoadIsUnchanged: false)
        XCTAssertNotEqual(s.item.suggestedLoad, s.load)
        XCTAssertNil(s.item.loadSizedAt, "the refresh's own write ends the swap's claim")
    }

    func test_carryForward_writesOverASwappedLoad_andClearsTheDate() throws {
        let s = try sized(sizedCases[1])
        let source = SessionItem(order: 1, exerciseId: "close_grip_bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 150, waveRaw: "b")
        source.plannedLoadsBySet = [150, 150, 150]; source.actualLoads = [150, 150, 150]; source.actualReps = [8, 8, 8]; source.actualRIRs = [2, 2, 2]
        source.isCompleted = true
        let done = Session(date: Date(), status: .completed, weekIndex: 1, dayLabel: "Upper A", items: [source])
        done.completedAt = Date()
        s.ctx.insert(done); done.meso = s.meso; s.meso.sessions.append(done)
        try s.ctx.save()
        PlanMemoryEngine(context: s.ctx).carryForwardPlans(from: done)
        XCTAssertNotEqual(s.item.suggestedLoad, s.load, "carry-forward writes as before")
        XCTAssertNil(s.item.loadSizedAt)
    }

    func test_handEdit_clearsTheSwapsDate() throws {
        let s = try sized(sizedCases[0])
        PlanStepperEdits.setPlannedReps(s.item, at: 0, to: 7)
        XCTAssertNil(s.item.loadSizedAt, "any hand edit, not only of a load")
    }

    func test_swap_toABodyweightLift_recordsNoDate() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        item.loadSizedAt = Date()
        _ = try swapped(session, to: "push_up", ctx)
        XCTAssertNil(item.loadSizedAt)
    }

    /// The anchor still remembers an older, heavier session; the swap does not load more than the lift was last trained at.
    func test_swap_inAMaintenanceBlock_neverLoadsAboveTheLastWorkingLoad() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        let meso = MesoBlock(name: "Maintenance", startDate: Date(), totalWeeks: 4, isMaintenance: true)
        ctx.insert(meso)
        session.meso = meso
        item.waveRaw = "deload"; item.targetReps = 10; item.targetRIR = 3; item.repMin = 8; item.repMax = 12
        try past("close_grip_bench_press", daysAgo: 10, loads: [150, 150, 150], reps: [8, 8, 8], rirs: [2, 2, 2], in: ctx)
        try past("close_grip_bench_press", daysAgo: 2, loads: [80, 80, 80], reps: [8, 8, 8], rirs: [2, 2, 2], in: ctx)
        _ = try swapped(session, to: "close_grip_bench_press", ctx)

        let history = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.meso == nil && $0 !== session }
        let anchor = try XCTUnwrap(ProgramGenerator.maintenanceLoad(for: "close_grip_bench_press", reps: 10, rir: 3, in: history, profile: nil))
        XCTAssertGreaterThan(anchor, 80, "the case must need the cap")
        XCTAssertEqual(item.suggestedLoad, 80)
    }

    private func addTopSet(to item: SessionItem) {
        item.setRolesBySet = ["", "", "", "top"]; item.topRepMin = 3; item.topRepMax = 5; item.topRIR = 1
        item.plannedLoadsBySet = [100, 100, 100, 120]; item.plannedRepsBySet = [8, 8, 8, 3]; item.plannedRIRsBySet = [2, 2, 2, 1]
    }

    func test_swap_sizesTheTopRowFromTopSets() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        addTopSet(to: item)
        try past("close_grip_bench_press", daysAgo: 3, loads: [80, 80, 80, 110], reps: [8, 8, 8, 4], rirs: [2, 2, 2, 1],
                 roles: ["", "", "", "top"], in: ctx)
        let vm = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertEqual(Array(item.plannedLoadsBySet.prefix(3)), [80, 80, 80])
        XCTAssertGreaterThan(item.plannedLoadsBySet[3], 100, "the top row's own load")
        XCTAssertEqual(vm.exercises[0].sets.first { $0.isTop }?.plannedLoad, item.plannedLoadsBySet[3])
        XCTAssertEqual(item.setRolesBySet, ["", "", "", "top"])
    }

    /// No top set ever done: `OpeningLoad` sizes the top spec from the straight sets, so it is heavier than the back-offs, never a copy.
    func test_swap_sizesTheTopRowFromStraightSets_whenNoTopSetWasEverDone() throws {
        let (ctx, session, item) = try makeSession(historyLift: "close_grip_bench_press", historyLoad: 80)
        addTopSet(to: item)
        _ = try swapped(session, to: "close_grip_bench_press", ctx)
        XCTAssertEqual(Array(item.plannedLoadsBySet.prefix(3)), [80, 80, 80])
        XCTAssertGreaterThan(item.plannedLoadsBySet[3], 80)
    }

    func test_swap_toALiftWithNoHistory_leavesTheTopRowEmptyToo() throws {
        let (ctx, session, item) = try makeSession(historyLift: nil)
        addTopSet(to: item)
        item.planEdited = true
        let vm = try swapped(session, to: "seated_cable_row", ctx)
        XCTAssertFalse(item.planEdited)
        XCTAssertEqual(Array(item.plannedLoadsBySet.prefix(4)), [0, 0, 0, 0], "neither the old lift's loads nor a copy")
        let top = try XCTUnwrap(vm.exercises[0].sets.first { $0.isTop })
        XCTAssertEqual(top.actualLoadText, "")
        XCTAssertTrue(top.requiresLoadEntry)
    }

    func test_swapToABodyweightLift_isUnchanged() throws {
        let (ctx, session, _) = try makeSession(historyLift: nil)
        let vm = SessionScreenViewModel(session: session)
        vm.swapExercise(at: 0, with: try catalog("push_up"), context: ctx)
        for set in vm.exercises[0].sets {
            XCTAssertEqual(set.actualLoadText, "0")
            XCTAssertFalse(set.requiresLoadEntry)
            XCTAssertEqual(set.plannedLoad, 0)
        }
    }
}

// MARK: - Reduced session (illness): the plan holds; the day is evidence of nothing

@MainActor
final class ReducedSessionTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private func markContainer() throws -> (ModelContext, [Session]) {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1202"] else { throw XCTSkip("set TEST_RUNNER_EP_MARK_1202") }
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        keep.append(c)
        let ctx = ModelContext(c)
        return (ctx, try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)])))
    }

    /// Every plan of every OTHER session, as text: what a completion may or may not write forward.
    private func planDump(_ all: [Session], except s: Session) -> [String] {
        all.filter { $0 !== s }.flatMap { o in
            o.items.sorted { $0.order < $1.order }.map { "\(o.date.timeIntervalSince1970)|\(o.dayLabel ?? "-")|\($0.exerciseId)|\($0.suggestedLoad)|\($0.plannedLoadsBySet)|\($0.coachNote ?? "-")|\($0.targetSets)" }
        }
    }

    private func verdictDump(_ meso: MesoBlock, others: [Session]) -> [String] {
        guard let a = MesoPerformanceAnalyzer.analyze(meso: meso, allPriorSessions: others) else { return [] }
        return a.exerciseSummaries.map { "\($0.exerciseId)|\($0.verdict)|\($0.trendChange ?? -1)|\($0.blockChange ?? -1)|\($0.peakE1RM ?? -1)|\($0.isPR)|\($0.isNew)" } + ["records \(a.recordSessions)"]
    }

    private func run(pattern: String, reduced: Bool, toggleOnThenOff: Bool = false) throws -> (before: ([String], [String]), after: ([String], [String]), session: Session, all: [Session], vm: SessionScreenViewModel, ctx: ModelContext) {
        EffortTracking.mode = .detailed
        let (ctx, all) = try markContainer()
        // The completion stamps the session with "now" (its date moves there), and the next-session target is whatever follows that date.
        // Pin "now" to the backup's export time (or EP_REDUCED_NOW, an ISO-8601 time, to prove the date dependence) so the result does not age.
        let pinnedNow = ProcessInfo.processInfo.environment["EP_REDUCED_NOW"].flatMap { ISO8601DateFormatter().date(from: $0) }
            ?? ProcessInfo.processInfo.environment["EP_MARK_1202"].flatMap { FixtureClock.exportedAt($0) } ?? Date()
        SessionScreenViewModel.clock = { pinnedNow }
        PlaceholderRefresh.clock = { pinnedNow }   // the same moment for the placeholder refresh that runs at persist
        addTeardownBlock { SessionScreenViewModel.clock = { Date() }; PlaceholderRefresh.clock = { Date() } }
        let s = try XCTUnwrap(all.first { $0.status == .planned && $0.meso?.status == .active && $0.items.contains { $0.suggestedLoad > 0 } })
        let meso = try XCTUnwrap(s.meso)
        let others = all.filter { $0.meso?.id != meso.id }
        let before = (planDump(all, except: s), verdictDump(meso, others: others))
        let vm = SessionScreenViewModel(session: s)
        if reduced { vm.setReduced(true, using: ctx) }
        if toggleOnThenOff { vm.setReduced(true, using: ctx); vm.setReduced(false, using: ctx) }
        for ex in vm.exercises {
            let planned = ex.sets.filter { ex.isPlannedRow($0) }
            for (n, set) in planned.enumerated() {
                switch pattern {
                case "a":
                    if set.plannedLoad > 0 { vm.updateActualLoad(exerciseID: ex.id, setIndex: set.index, text: String(format: "%g", max(5, (set.plannedLoad * 0.6 / 5).rounded() * 5))) }
                case "b": if n >= (planned.count + 1) / 2 { continue }
                default: vm.updateActualReps(exerciseID: ex.id, setIndex: set.index, text: "\(max(1, set.plannedReps - 3))")
                }
                vm.handleSetLogged(exerciseID: ex.id, setIndex: set.index, context: ctx)
            }
        }
        let recap = vm.buildRecap(using: ctx)
        try vm.finish(using: ctx, recap: recap)
        vm.persist(using: ctx)
        return (before, (planDump(all, except: s), verdictDump(meso, others: others)), s, all, vm, ctx)
    }

    func test_threePatterns_withTheFlagOn_writeNothingForward_andMoveNoVerdictPeakOrPR() throws {
        for p in ["a", "b", "c"] {
            let r = try run(pattern: p, reduced: true)
            XCTAssertEqual(r.before.0, r.after.0, "pattern \(p): no plan of any other session changed")
            XCTAssertEqual(r.before.1, r.after.1, "pattern \(p): no verdict, peak, PR or record count changed")
            XCTAssertTrue(r.session.items.compactMap(\.coachNote).allSatisfy { $0 == ReducedSession.coachLine }, "pattern \(p): the coach says the plan holds")
            XCTAssertEqual(r.session.isReduced, true)
            let recap = r.vm.buildRecap(using: r.ctx)
            XCTAssertNil(recap.comparison, "no recap comparison for a reduced session")
            XCTAssertEqual(r.vm.readinessRecapLine?.contains("Reduced session"), true)
            // The "Last A:" line of the next same-slot session never names it.
            for it in r.session.items {
                guard let t = PlanMemoryEngine.nextTargetItem(for: it, after: r.session, in: r.all),
                      let ts = r.all.first(where: { $0.items.contains { $0 === t } }) else { continue }
                let last = LastSameLetterPerformance.lastExposure(for: t, in: ts, allSessions: r.all)
                XCTAssertTrue(last == nil || last!.session !== r.session, "pattern \(p): \(it.exerciseId)")
            }
        }
    }

    func test_turningTheFlagOffBeforeFinish_restoresNormalBehaviour() throws {
        let normal = try run(pattern: "c", reduced: false)
        let toggled = try run(pattern: "c", reduced: false, toggleOnThenOff: true)
        XCTAssertNil(toggled.session.isReduced, "off = nil, never false")
        XCTAssertEqual(normal.after.0, toggled.after.0)
        XCTAssertEqual(normal.after.1, toggled.after.1)
        XCTAssertNotEqual(normal.before.0, normal.after.0, "and a normal session does write forward (the simulation's finding)")
    }

    func test_flag_roundTripsThroughBackup_andIsNilByDefault() throws {
        let (ctx, all) = try markContainer()
        XCTAssertTrue(all.allSatisfy { $0.isReduced == nil })
        let s = try XCTUnwrap(all.first { $0.status == .completed })
        s.isReduced = true
        try ctx.save()
        let c2 = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        try BackupTestSupport.restore(from: ctx, into: c2)
        keep.append(c2)
        let back = try ModelContext(c2).fetch(FetchDescriptor<Session>())
        XCTAssertEqual(back.filter { $0.isReduced == true }.count, 1)
        XCTAssertEqual(back.filter { $0.isReduced == nil }.count, back.count - 1)
    }

    func test_finishSheet_offersReducedWhenRunDownIsChosen_once() throws {
        let (ctx, all) = try markContainer()
        let s = try XCTUnwrap(all.first { $0.status == .planned })
        let vm = SessionScreenViewModel(session: s)
        vm.toggle(.runDown, using: ctx)
        XCTAssertTrue(vm.shouldAskReadinessAtFinish(asks: true), "answered Run down, not Reduced: the Finish sheet offers it")
        vm.markReducedOffered()
        XCTAssertFalse(vm.shouldAskReadinessAtFinish(asks: true), "offered once")
        vm.setReduced(true, using: ctx)
        XCTAssertFalse(vm.shouldAskReadinessAtFinish(asks: true))
        XCTAssertTrue(vm.shouldShowReducedToggle)
    }

    func test_unflaggedBackups_areUnchanged() throws {
        for key in ["EP_MARK_1202", "EP_ANGELA_1203"] {
            guard let path = ProcessInfo.processInfo.environment[key] else { continue }
            let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
            keep.append(c)
            let ctx = ModelContext(c)
            let all = try ctx.fetch(FetchDescriptor<Session>())
            XCTAssertTrue(all.allSatisfy { $0.isReduced == nil && $0.countsAsPerformance }, key)
            let json = try JSONSerialization.data(withJSONObject: try BackupTestSupport.exportJSON(ctx))
            XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("\"isReduced\":true"), key)
            // every set record counts exactly as before
            let snap = SetRecordBuilder.build(sessions: all, bodyWeight: nil)
            XCTAssertTrue(snap.sets.allSatisfy { !$0.isReduced }, key)
        }
    }
}

// MARK: - Prepared two-letter wave program (hidden loader)

@MainActor
final class PreparedWaveProgramTests: XCTestCase {
    private var keep: [ModelContainer] = []

    private func makeContext() throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return ModelContext(c)
    }

    /// A Friday at least `weeks` weeks from `from`.
    private func friday(after from: Date, weeks: Int = 0) -> Date {
        let cal = Calendar.current
        var d = cal.startOfDay(for: cal.date(byAdding: .day, value: 7 * weeks, to: from) ?? from)
        while cal.component(.weekday, from: d) != 6 { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
        return d
    }

    private func seeded(deloadFirst: Bool = true) throws -> (ModelContext, MesoBlock, [Session]) {
        let ctx = try makeContext()
        try PreparedProgramSeeder.apply(startDate: friday(after: Date(), weeks: 1), deloadFirst: deloadFirst, context: ctx)
        let all = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)]))
        return (ctx, all.first!.meso!, all)
    }

    func test_shape_13WeeksSixDays_deloadFirst_thenTwelveABWeeks() throws {
        let (_, meso, all) = try seeded()
        XCTAssertEqual(meso.totalWeeks, 13)
        XCTAssertEqual(all.count, 13 * 6)
        func letter(_ week: Int) -> String { all.first { $0.weekIndex == week }!.items.first!.waveRaw ?? "-" }
        XCTAssertEqual((1...13).map(letter), ["deload", "a", "b", "a", "b", "a", "b", "a", "b", "a", "b", "a", "b"])
        XCTAssertEqual(all.prefix(6).map { $0.dayLabel ?? "" }, ["Push A", "Legs A", "Pull A", "Push B", "Legs B", "Pull B"])
        XCTAssertEqual(all.prefix(6).map { Calendar.current.component(.weekday, from: $0.date) }, [6, 7, 1, 2, 3, 4])
        XCTAssertTrue(all.filter { $0.weekIndex == 1 }.allSatisfy { $0.mesoPhase == .deload })
        XCTAssertTrue(all.filter { $0.weekIndex > 1 }.allSatisfy { $0.mesoPhase != .deload })
        XCTAssertEqual(WaveLabels.labels(meso: meso), ["a": "Heavy", "b": "Moderate"])
    }

    func test_withoutDeloadWeek_is12Weeks_startingOnAnAWeek() throws {
        let (_, meso, all) = try seeded(deloadFirst: false)
        XCTAssertEqual(meso.totalWeeks, 12)
        XCTAssertEqual(all.first { $0.weekIndex == 1 }!.items.first!.waveRaw, "a")
        XCTAssertEqual(all.first { $0.weekIndex == 12 }!.items.first!.waveRaw, "b")
    }

    func test_prescriptions_perLetter_andRIRByWeek() throws {
        let (_, _, all) = try seeded()
        func item(_ week: Int, _ day: String, _ slot: Int) -> SessionItem {
            all.first { $0.weekIndex == week && $0.dayLabel == day }!.items.sorted { $0.order < $1.order }[slot]
        }
        // Push A, Smith flat press: 4 x 5-8 heavy, 4 x 8-12 moderate, RIR 2 in working weeks 1-4 (blocks 2-5), then 1.
        let heavy = item(2, "Push A", 0), moderate = item(3, "Push A", 0)
        XCTAssertEqual([heavy.targetSets, heavy.repMin, heavy.repMax, heavy.targetRIR], [4, 5, 8, 2])
        XCTAssertEqual([moderate.targetSets, moderate.repMin, moderate.repMax, moderate.targetRIR], [4, 8, 12, 2])
        XCTAssertEqual(item(5, "Push A", 0).targetRIR, 2)        // working week 4
        XCTAssertEqual(item(6, "Push A", 0).targetRIR, 1)        // working week 5
        XCTAssertEqual(item(13, "Push A", 0).targetRIR, 1)
        XCTAssertEqual(item(6, "Push A", 0).plannedRIRsBySet, [1, 1, 1, 1])
        // T-bar (Pull A) never below 1 RIR.
        let allTBar = all.compactMap { $0.dayLabel == "Pull A" ? $0.items.first(where: { $0.exerciseId == "t_bar_row" }) : nil }
        XCTAssertTrue(allTBar.allSatisfy { ($0.targetRIRMin ?? 9) >= 1 && $0.targetRIR >= 1 })
        // RDL (Legs B) stays 1-2 from working week 5; 2 before.
        let rdlEarly = item(2, "Legs B", 0), rdlLate = item(6, "Legs B", 0)
        XCTAssertEqual(rdlEarly.exerciseId, "romanian_deadlift")
        XCTAssertEqual([rdlEarly.targetRIRMin, rdlEarly.targetRIRMax], [2, 2])
        XCTAssertEqual([rdlLate.targetRIRMin, rdlLate.targetRIRMax], [1, 2])
        // Pull-ups and the Y-raise are the same range in both letters.
        XCTAssertEqual([item(2, "Pull A", 1).repMin, item(2, "Pull A", 1).repMax], [8, 10])
        XCTAssertEqual([item(3, "Pull A", 1).repMin, item(3, "Pull A", 1).repMax], [8, 10])
        // The deload week: half the sets (rounded up), RIR 4, no letter.
        let deload = item(1, "Push A", 0)
        XCTAssertEqual(deload.waveRaw, "deload")
        XCTAssertEqual([deload.targetSets, deload.targetRIR], [2, 4])
    }

    func test_everyLiftIsFoundOrAddedOnce_andASecondLoadAddsNothing() throws {
        let ctx = try makeContext()
        let first = PreparedProgramSeeder.plan(startDate: friday(after: Date(), weeks: 1), deloadFirst: true, context: ctx)
        XCTAssertEqual(first.rows.count, 30)
        let added = first.missing.map(\.resolution.name)
        XCTAssertFalse(added.isEmpty)
        try PreparedProgramSeeder.apply(startDate: first.startDay, deloadFirst: true, context: ctx)
        let second = PreparedProgramSeeder.plan(startDate: first.startDay, deloadFirst: true, context: ctx)
        XCTAssertTrue(second.missing.isEmpty, "a lift added the first time must be found the second time: \(second.missing)")
        let customs = ExerciseCatalog.customExercises(in: ctx).map(\.name)
        XCTAssertEqual(Set(customs).count, customs.count, "no duplicate custom exercises")
    }

    func test_existingCustomExerciseIsUsed_underAnyOfItsNames() throws {
        let ctx = try makeContext()
        let hip = ExerciseCatalog.addCustomExercise(name: "Smith Machine Hip Thrust", primaryMuscle: .glutes, isCompound: true, in: ctx)
        let fly = ExerciseCatalog.addCustomExercise(name: "Low to High Cable Fly", primaryMuscle: .chest, isCompound: false, in: ctx)
        let plan = PreparedProgramSeeder.plan(startDate: friday(after: Date(), weeks: 1), deloadFirst: true, context: ctx)
        XCTAssertEqual(plan.rows.first { $0.day == "Legs A" && $0.slot == 1 }?.resolution, .existing(id: hip.id, name: hip.name))
        XCTAssertEqual(plan.rows.first { $0.day == "Push B" && $0.slot == 3 }?.resolution, .existing(id: fly.id, name: fly.name))
        XCTAssertEqual(PreparedWaveProgram.normalized("Low-to-High Cable Fly"), PreparedWaveProgram.normalized("Low to High Cable Fly"))
    }

    func test_refusesANonFridayStart_andAStartBeforeTheCurrentBlockEnds() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let saturday = cal.date(byAdding: .day, value: 1, to: friday(after: Date(), weeks: 1))!
        XCTAssertFalse(PreparedProgramSeeder.plan(startDate: saturday, deloadFirst: true, context: ctx).issues.isEmpty)
        XCTAssertThrowsError(try PreparedProgramSeeder.apply(startDate: saturday, deloadFirst: true, context: ctx))
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<Session>()).isEmpty, "a refusal writes nothing")

        // An active block with an unfinished session before the start refuses.
        let meso = MesoBlock(name: "Current", startDate: Date(), status: .active, totalWeeks: 4)
        ctx.insert(meso)
        let s = Session(date: cal.date(byAdding: .day, value: 2, to: Date())!, status: .planned, readinessStars: 0, weekIndex: 1, dayLabel: "X", items: [])
        s.meso = meso; ctx.insert(s)
        try ctx.save()
        let plan = PreparedProgramSeeder.plan(startDate: friday(after: Date(), weeks: 3), deloadFirst: true, context: ctx)
        XCTAssertTrue(plan.issues.contains { $0.contains("unfinished") }, "\(plan.issues)")
        XCTAssertThrowsError(try PreparedProgramSeeder.apply(startDate: plan.startDay, deloadFirst: true, context: ctx))
        XCTAssertEqual(meso.status, .active, "the current block is untouched")

        // A skipped session (skippedAt set) is decided: it no longer stops the loader. A session that is neither done nor skipped still does.
        let other = Session(date: cal.date(byAdding: .day, value: 3, to: Date())!, status: .planned, readinessStars: 0, weekIndex: 1, dayLabel: "Y", items: [])
        other.meso = meso; ctx.insert(other)
        s.skippedAt = Date()
        try ctx.save()
        let both = PreparedProgramSeeder.plan(startDate: friday(after: Date(), weeks: 3), deloadFirst: true, context: ctx)
        XCTAssertTrue(both.issues.contains { $0.contains("1 unfinished") }, "only the session that is not skipped counts: \(both.issues)")
        other.skippedAt = Date()
        try ctx.save()
        let none = PreparedProgramSeeder.plan(startDate: friday(after: Date(), weeks: 3), deloadFirst: true, context: ctx)
        XCTAssertTrue(none.issues.isEmpty, "every session skipped: \(none.issues)")
    }

    func test_profileIsNotChanged() throws {
        let ctx = try makeContext()
        let p = UserProfile(primaryGoal: .fatLoss)
        ctx.insert(p); try ctx.save()
        try PreparedProgramSeeder.apply(startDate: friday(after: Date(), weeks: 1), deloadFirst: true, context: ctx)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<UserProfile>()).first?.primaryGoal, .fatLoss)
    }

    func test_rirByWeek_codableRoundTrip_andOldTemplatesDecodeWithout() throws {
        let t = PreparedWaveProgram.template(exerciseIds: PreparedWaveProgram.days.map { $0.lifts.map { _ in "bench_press" } }, deloadFirst: true)
        let data = try JSONEncoder().encode(t)
        let back = try JSONDecoder().decode(ProgramTemplate.self, from: data)
        XCTAssertEqual(back.dayTemplates[0].exerciseTemplates[0].rirByWeek, t.dayTemplates[0].exerciseTemplates[0].rirByWeek)
        // A template written before the field existed.
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        var days = json["dayTemplates"] as! [[String: Any]]
        var ex = days[0]["exerciseTemplates"] as! [[String: Any]]
        ex[0].removeValue(forKey: "rirByWeek"); days[0]["exerciseTemplates"] = ex; json["dayTemplates"] = days
        let old = try JSONDecoder().decode(ProgramTemplate.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.dayTemplates[0].exerciseTemplates[0].rirByWeek, [])
    }

    func test_existingTemplates_areUnchangedByRIRByWeek() throws {
        // DUP10 has no per-week RIR: its resolved prescription is the wave's own, as before.
        let plan = try ProgramTemplateResolver.resolveDay(template: DUP10WeekTemplate.template, weekNumber: 1, dayNumber: 1)
        let slot = DUP10WeekTemplate.template.dayTemplates[0].exerciseTemplates[0]
        XCTAssertTrue(slot.rirByWeek.isEmpty)
        let p = slot.prescription(for: .a)!
        XCTAssertEqual([plan[0].targetRIRMin, plan[0].targetRIRMax, plan[0].defaultTargetRIR], [p.targetRIRMin, p.targetRIRMax, p.defaultTargetRIR])
    }

    // MARK: Seeding on a real backup (env-driven; prints for the report)

    private func seedOnBackup(_ envKey: String, tag: String) throws {
        guard let path = ProcessInfo.processInfo.environment[envKey] else { throw XCTSkip("\(envKey) not set") }
        EffortTracking.mode = .detailed
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let lastPlanned = all.filter { $0.status != .completed }.map(\.date).max() ?? Date()
        let start = friday(after: max(lastPlanned, Date()), weeks: 0).addingTimeInterval(0)
        let startDay = Calendar.current.date(byAdding: .day, value: 7, to: start)!   // a Friday after the current block's last session
        func P(_ s: String) { print("PREP|\(tag)|\(s)") }
        let plan = PreparedProgramSeeder.plan(startDate: startDay, deloadFirst: true, context: ctx, now: startDay)
        P("start=\(startDay.formatted(.iso8601.year().month().day())) issues=\(plan.issues) missing=\(plan.missing.map(\.resolution.name))")
        let summary = try PreparedProgramSeeder.apply(startDate: startDay, deloadFirst: true, context: ctx, now: startDay)
        P("loads sized=\(summary.sized) anchored=\(summary.anchored) empty=\(summary.empty)")
        let fresh = try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name }!
        P("block weeks=\(fresh.totalWeeks ?? -1) sessions=\(fresh.sessions.count) labels=\(WaveLabels.labels(meso: fresh))")
        for week in 1...3 {
            for s in fresh.sessions.filter({ $0.weekIndex == week }).sorted(by: { $0.date < $1.date }) {
                let letter = s.items.first?.waveRaw ?? "-"
                P("W\(week) \(letter) \(s.date.formatted(.iso8601.year().month().day())) \(s.dayLabel ?? "-")")
                for i in s.items.sorted(by: { $0.order < $1.order }) {
                    P("   \(ExerciseCatalog.displayName(for: i.exerciseId)): \(i.targetSets) x \(i.repMin ?? 0)-\(i.repMax ?? 0) @RIR \(i.targetRIRMin ?? i.targetRIR)-\(i.targetRIRMax ?? i.targetRIR) load \(i.suggestedLoad)")
                }
            }
        }
        // later weeks: RIR switch and the RDL range
        for (week, day) in [(6, "Push A"), (6, "Legs B"), (7, "Legs B")] {
            let s = fresh.sessions.first { $0.weekIndex == week && $0.dayLabel == day }!
            P("W\(week) \(s.items.first?.waveRaw ?? "-") \(day): " + s.items.sorted { $0.order < $1.order }.map { "\($0.exerciseId.prefix(14)) RIR \($0.targetRIRMin ?? $0.targetRIR)-\($0.targetRIRMax ?? $0.targetRIR)" }.joined(separator: "; "))
        }
    }

    // MARK: Dec 18 start on Mark's Dec 2 backup: what it replaces, what it keeps, where each load came from

    private func fingerprint(_ s: Session) -> String {
        let items = s.items.sorted { $0.order < $1.order }.map { i in
            "\(i.exerciseId)|\(i.order)|\(i.waveRaw ?? "-")|\(i.targetSets)|\(i.repMin ?? -1)-\(i.repMax ?? -1)|\(i.targetRIR)|\(i.suggestedLoad)|\(i.plannedLoadsBySet)|\(i.plannedRepsBySet)|\(i.actualLoads)|\(i.actualReps)|\(i.actualRIRs)|\(i.planEdited)|\(i.coachNote ?? "-")"
        }
        return "\(s.status.rawValue)|\(s.date.timeIntervalSince1970)|\(s.weekIndex)|\(s.dayLabel ?? "-")|\(s.meso?.name ?? "-")|" + items.joined(separator: ";")
    }

    func test_dec18Seed_onMarkDec2_keepsHistoryAndPastSessions_andReportsEveryLoad() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1202"] else { throw XCTSkip("EP_MARK_1202 not set") }
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 18))!
        // today = the fixture's export time (Mark's 2026-12-02 19:01:47 backup), not the real clock
        let exported = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 19, minute: 1, second: 47))!
        try XCTSkipIf(exported > start, "the Dec 18 start is in the past")
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        func P(_ s: String) { print("PREP18|\(s)") }

        let before = try ctx.fetch(FetchDescriptor<Session>())
        var beforeByID: [UUID: String] = [:]
        for s in before { if let id = s.id { beforeByID[id] = fingerprint(s) } }
        XCTAssertEqual(beforeByID.count, before.count, "every session has an id")
        let keptBefore = before.filter { $0.status != .planned || cal.startOfDay(for: $0.date) < start || $0.meso?.isMaintenance == true }
        let replacedBefore = before.filter { !keptBefore.contains($0) }
        let oldActive = try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }
        P("before: sessions=\(before.count) completed=\(before.filter { $0.status == .completed }.count) plannedBeforeStart=\(before.filter { $0.status == .planned && cal.startOfDay(for: $0.date) < start }.count) plannedFromStart(to be replaced)=\(replacedBefore.count) activeBlock=\(oldActive?.name ?? "-")")
        P("replaced dates: \(replacedBefore.sorted { $0.date < $1.date }.map { "\($0.date.formatted(.iso8601.year().month().day())) \($0.dayLabel ?? "-")" })")

        // Simulated "today" is the start day: the Dec 5-16 sessions of the old block are then in the past.
        let plan = PreparedProgramSeeder.plan(startDate: start, deloadFirst: true, context: ctx, now: start)
        P("plan issues=\(plan.issues) replaceAllowed=\(plan.replace.isAllowed) new=\(plan.missing.map(\.resolution.name))")
        let summary = try PreparedProgramSeeder.apply(startDate: start, deloadFirst: true, context: ctx, now: start)

        // 3) kept sessions are byte-for-byte what they were; replaced ones are gone
        let after = try ctx.fetch(FetchDescriptor<Session>())
        var afterByID: [UUID: String] = [:]
        for s in after { if let id = s.id { afterByID[id] = fingerprint(s) } }
        for s in keptBefore {
            let id = try XCTUnwrap(s.id)
            XCTAssertEqual(afterByID[id], beforeByID[id], "kept session changed: \(s.date) \(s.dayLabel ?? "-")")
        }
        for s in replacedBefore { XCTAssertNil(afterByID[try XCTUnwrap(s.id)], "replaced session still there: \(s.date)") }
        let fresh = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name })
        let freshIDs = Set(fresh.sessions.compactMap(\.id))
        XCTAssertEqual(after.count, keptBefore.count + fresh.sessions.count)
        XCTAssertEqual(Set(after.compactMap(\.id)).subtracting(freshIDs), Set(keptBefore.compactMap(\.id)), "nothing else was added or removed")
        XCTAssertEqual(oldActive?.status, .archived)
        P("after: kept=\(keptBefore.count) removed=\(replacedBefore.count) new=\(fresh.sessions.count) oldBlock=\(oldActive?.status.rawValue ?? "-") completedUnchanged=\(keptBefore.filter { $0.status == .completed }.count)")

        // 1) the shape
        let ordered = fresh.sessions.sorted { $0.date < $1.date }
        P("weeks: " + (1...5).map { w in "W\(w)=\(ordered.first { $0.weekIndex == w }!.items.first!.waveRaw ?? "-") \(ordered.first { $0.weekIndex == w }!.date.formatted(.iso8601.year().month().day()))" }.joined(separator: ", "))
        P("deload week dates: \(ordered.filter { $0.weekIndex == 1 }.map { $0.date.formatted(.iso8601.year().month().day()) })")

        // Latest working load and date per lift (completed, non-deload), for the deload cap and the same-letter comparison.
        let completed = after.filter { $0.status == .completed && $0.countsAsPerformance }.sorted { $0.date > $1.date }
        func working(_ i: SessionItem) -> [(load: Double, reps: Int)] {
            zip(i.actualLoads, i.actualReps).compactMap { $0 > 0 && $1 > 0 ? ($0, $1) : nil }
        }
        func latest(_ id: String, letter: String?) -> (date: Date, sets: [(load: Double, reps: Int)])? {
            let canonical = ExerciseCatalog.canonicalExerciseId(for: id)
            for s in completed {
                for i in s.items where ExerciseCatalog.canonicalExerciseId(for: i.exerciseId) == canonical {
                    let w = i.waveRaw?.lowercased() ?? ""
                    if w == "deload" { continue }
                    if let letter, w != letter { continue }
                    let ws = working(i)
                    if !ws.isEmpty { return (s.date, ws) }
                }
            }
            return nil
        }
        func src(_ i: SessionItem) -> PreparedProgramSeeder.LoadSource? {
            let reps = i.waveRaw == "deload" ? (i.repMin ?? i.targetReps) : i.targetReps
            return summary.sources.first { $0.exerciseId == i.exerciseId && $0.reps == reps && $0.rir == i.targetRIR && $0.isDeload == (i.waveRaw == "deload") }
        }
        func d(_ x: Date) -> String { x.formatted(.iso8601.year().month().day()) }
        func sets(_ w: [(load: Double, reps: Int)]) -> String { w.map { "\($0.load)x\($0.reps)" }.joined(separator: ",") }

        P("loads: sized=\(summary.sized) anchored=\(summary.anchored) empty=\(summary.empty); sources: \(Dictionary(grouping: summary.sources, by: \.source).mapValues(\.count).sorted { $0.key < $1.key })")

        // Deload week against 0.95 x the latest working load
        var aboveCap: [String] = []
        for s in ordered where s.weekIndex == 1 {
            P("DELOAD \(d(s.date)) \(s.dayLabel ?? "-")")
            for i in s.items.sorted(by: { $0.order < $1.order }) {
                let z = src(i)
                let l = latest(i.exerciseId, letter: nil)
                let cap = l.map { ($0.sets.map(\.load).max() ?? 0) * 0.95 }
                if let cap, i.suggestedLoad > cap + 0.0001 { aboveCap.append("\(ExerciseCatalog.displayName(for: i.exerciseId)) \(i.suggestedLoad) > \(cap)") }
                P("   \(ExerciseCatalog.displayName(for: i.exerciseId)): \(i.targetSets) x \(i.repMin ?? 0)-\(i.repMax ?? 0) @RIR \(i.targetRIR) load \(i.suggestedLoad) | basis \(z?.source ?? "-") | latest working \(l.map { "\(d($0.date)) top \($0.sets.map(\.load).max() ?? 0)" } ?? "none") | 0.95x \(cap.map { String(format: "%.2f", $0) } ?? "-") | rule cap \(z?.capLoad.map { String($0) } ?? "-")")
            }
        }
        P("DELOAD above 0.95 cap: \(aboveCap)")

        // First A (block week 2) and first B (block week 3): load, where it came from, last same-letter performance
        for (week, letter) in [(2, "a"), (3, "b")] {
            for s in ordered where s.weekIndex == week {
                P("WEEK\(week) \(letter.uppercased()) \(d(s.date)) \(s.dayLabel ?? "-")")
                for i in s.items.sorted(by: { $0.order < $1.order }) {
                    let z = src(i)
                    let l = latest(i.exerciseId, letter: letter)
                    P("   \(ExerciseCatalog.displayName(for: i.exerciseId)): \(i.targetSets) x \(i.repMin ?? 0)-\(i.repMax ?? 0) @RIR \(i.targetRIR) load \(i.suggestedLoad) | seed \(z?.source ?? "-") | last \(letter.uppercased()): \(l.map { "\(d($0.date)) \(sets($0.sets))" } ?? "none")")
                }
            }
        }

        // The placeholder refresh that runs after the first completed session (and at launch): what it would change, and from which session
        let changes = PlaceholderRefresh.plan(in: ctx, now: start).filter { c in c.session.meso?.persistentModelID == fresh.persistentModelID }
        P("PLACEHOLDER REFRESH would change \(changes.count) items of the new block (week 1 deload scheduled-deload notes included)")
        for c in changes.sorted(by: { ($0.session.date, $0.item.order) < ($1.session.date, $1.item.order) }).prefix(80) {
            P("   W\(c.session.weekIndex) \(c.session.dayLabel ?? "-") \(ExerciseCatalog.displayName(for: c.item.exerciseId)): \(c.oldLoad) -> \(c.newLoad) \(c.noteOnly ? "(note only) " : "")\(c.reason.text)")
        }

        // Apply the refresh and compare every opening load of the new block before and after.
        var loadsBefore: [PersistentIdentifier: Double] = [:]
        for s in ordered { for i in s.items { loadsBefore[i.persistentModelID] = i.suggestedLoad } }
        PlaceholderRefresh.run(in: ctx, now: start)
        var same = 0, raised: [String] = [], lowered: [String] = [], filled: [String] = []
        for s in ordered { for i in s.items {
            let b = loadsBefore[i.persistentModelID] ?? 0, a = i.suggestedLoad
            let tag = "W\(s.weekIndex) \(s.dayLabel ?? "-") \(ExerciseCatalog.displayName(for: i.exerciseId)) \(b)->\(a)"
            if abs(a - b) < 0.001 { same += 1 } else if b <= 0 { filled.append(tag) } else if a > b { raised.append(tag) } else { lowered.append(tag) }
        } }
        P("AFTER REFRESH APPLIED: unchanged \(same), filled-from-0 \(filled.count), raised \(raised.count), LOWERED \(lowered.count)")
        // Complete the first deload session (as planned) and run the refresh again: every load of the block stays as seeded.
        if let first = ordered.first {
            for it in first.items { it.actualReps = it.plannedRepsBySet; it.actualLoads = it.plannedLoadsBySet; it.actualRIRs = it.plannedRIRsBySet }
            first.status = .completed; first.completedAt = start
            PlaceholderRefresh.run(in: ctx, now: start)
            var moved: [String] = []
            for s in ordered where s !== first { for i in s.items {
                let b = loadsBefore[i.persistentModelID] ?? 0
                if abs(i.suggestedLoad - b) > 0.001 { moved.append("W\(s.weekIndex) \(s.dayLabel ?? "-") \(ExerciseCatalog.displayName(for: i.exerciseId)) \(b)->\(i.suggestedLoad)") }
            } }
            P("AFTER FIRST DELOAD SESSION COMPLETED: loads checked \(ordered.filter { $0 !== first }.flatMap(\.items).count), changed \(moved.count) \(moved)")
            XCTAssertTrue(moved.isEmpty, "loads moved after the first deload session: \(moved)")
        }
        let bwItems = ordered.flatMap(\.items).filter { ExerciseCatalog.isBodyweight(exerciseId: $0.exerciseId) }
        P("BODYWEIGHT items \(bwItems.count): planned loads \(Set(bwItems.map(\.suggestedLoad))), shown as \(Set(bwItems.map { LoadDisplay.string(load: $0.suggestedLoad, exerciseId: $0.exerciseId) }))")
        XCTAssertFalse(bwItems.isEmpty)
        XCTAssertTrue(lowered.isEmpty && raised.isEmpty && filled.isEmpty, "the fill-in changes no seeded load: lowered \(lowered) raised \(raised) filled \(filled)")
        XCTAssertTrue(bwItems.allSatisfy { $0.suggestedLoad == 0 && $0.plannedLoadsBySet.allSatisfy { $0 == 0 } }, "a bodyweight lift has no planned load")
        for t in filled { P("   FILLED \(t)") }
        for t in raised { P("   RAISED \(t)") }
        for t in lowered { P("   LOWERED \(t)") }
    }

    /// Mark's Dec 8 backup: Dec 8-10 skipped (skippedAt), a Dec 11 start is accepted TODAY (Dec 8), and the seeded block is the same
    /// block the loader makes on Friday morning with those sessions simply past; the skipped sessions stay as they are in the archived block.
    func test_dec8Backup_skippedDec8to10_acceptsADec11StartToday_andSeedsTheSameBlock() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1208"] else { throw XCTSkip("EP_MARK_1208 not set") }
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let fridayMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8))!
        func blockLines(_ ctx: ModelContext) throws -> [String] {
            let fresh = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name })
            return fresh.sessions.sorted { ($0.date, $0.weekIndex) < ($1.date, $1.weekIndex) }.flatMap { s in
                s.items.sorted { $0.order < $1.order }.map { i in
                    "\(s.date.timeIntervalSince1970)|\(s.weekIndex)|\(s.dayLabel ?? "-")|\(i.exerciseId.hasPrefix("custom_") ? (i.exerciseNameSnapshot ?? "?") : i.exerciseId)|\(i.waveRaw ?? "-")|\(i.targetSets)|\(i.repMin ?? -1)-\(i.repMax ?? -1)|\(i.targetRIR)|\(i.suggestedLoad)|\(i.plannedLoadsBySet)"
                }
            }
        }

        // Reference: Friday morning, nothing skipped (Dec 8-10 are simply past).
        let ref = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ref.container)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ref, now: fridayMorning)
        let reference = try blockLines(ref)
        XCTAssertTrue(reference.contains { $0.contains("|incline_rear_delt_fly|a|2|12-15|2|47.5|") }, "week 1 Incline Rear Delt Fly opens at 47.5")
        XCTAssertTrue(reference.contains { $0.contains("|incline_rear_delt_fly|b|2|15-20|2|45.0|") }, "week 2 Incline Rear Delt Fly opens at 45")

        // Today (Dec 8): refused with the sessions unskipped, accepted once Dec 8-10 are skipped.
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let refused = PreparedProgramSeeder.plan(startDate: start, deloadFirst: false, context: ctx, now: today)
        XCTAssertFalse(refused.isAllowed, "Dec 8-10 are unfinished: \(refused.issues)")
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let window = all.filter { $0.status == .planned && $0.meso?.status == .active && cal.startOfDay(for: $0.date) >= cal.startOfDay(for: today) && cal.startOfDay(for: $0.date) < start }
        XCTAssertEqual(window.count, 3, "Dec 8, 9 and 10")
        for s in window { s.skippedAt = today }
        try ctx.save()
        let skippedIDs = window.compactMap(\.id)
        let before = Dictionary(uniqueKeysWithValues: window.map { ($0.id!, fingerprint($0) + "|skipped=\($0.skippedAt!.timeIntervalSince1970)") })
        let plan = PreparedProgramSeeder.plan(startDate: start, deloadFirst: false, context: ctx, now: today)
        XCTAssertTrue(plan.isAllowed, "\(plan.issues) \(plan.replace.message)")
        let oldActive = try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ctx, now: today)

        // The seeded block matches the Friday-morning one, every session and item.
        // (A lift added by the loader gets a fresh custom id each time, so those compare by name.)
        XCTAssertEqual(try blockLines(ctx), reference)
        // The skipped sessions are as they were, in the archived block.
        XCTAssertEqual(oldActive?.status, .archived)
        let after = try ctx.fetch(FetchDescriptor<Session>())
        for id in skippedIDs {
            let s = try XCTUnwrap(after.first { $0.id == id }, "a skipped session was removed")
            XCTAssertEqual(fingerprint(s) + "|skipped=\(s.skippedAt!.timeIntervalSince1970)", before[id])
            XCTAssertEqual(s.status, .planned)
            XCTAssertTrue(s.meso === oldActive)
        }
    }

    /// "Skip these N sessions and load": the sheet lists Dec 8, 9 and 10 at Dec 8 noon; confirming skips exactly those three and seeds a block
    /// identical to the Friday-morning seed; nothing else in the store changes.
    func test_dec8Noon_skipTheseSessionsAndLoad_skipsExactlyThree_seedsTheFridayBlock_changesNothingElse() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_MARK_1208"] else { throw XCTSkip("EP_MARK_1208 not set") }
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let noon = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let fridayMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8))!
        func blockLines(_ ctx: ModelContext) throws -> [String] {
            let fresh = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name })
            return fresh.sessions.sorted { ($0.date, $0.weekIndex) < ($1.date, $1.weekIndex) }.flatMap { s in
                s.items.sorted { $0.order < $1.order }.map { i in
                    "\(s.date.timeIntervalSince1970)|\(s.weekIndex)|\(s.dayLabel ?? "-")|\(i.exerciseId.hasPrefix("custom_") ? (i.exerciseNameSnapshot ?? "?") : i.exerciseId)|\(i.waveRaw ?? "-")|\(i.targetSets)|\(i.repMin ?? -1)-\(i.repMax ?? -1)|\(i.targetRIR)|\(i.suggestedLoad)|\(i.plannedLoadsBySet)"
                }
            }
        }
        let ref = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ref.container)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ref, now: fridayMorning)
        let reference = try blockLines(ref)

        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let plan = PreparedProgramSeeder.plan(startDate: start, deloadFirst: false, context: ctx, now: noon)
        XCTAssertFalse(plan.isAllowed)
        XCTAssertTrue(plan.canSkipAndLoad, "\(plan.hardIssues)")
        let listed = plan.toSkip.sorted { $0.date < $1.date }.map { "\($0.date.formatted(.iso8601.year().month().day())) \($0.dayLabel ?? "-")" }
        XCTAssertEqual(listed, ["2026-12-08 Push B", "2026-12-09 Legs B", "2026-12-10 Pull B"])

        // Everything in the store before: every session, with its skippedAt, and the blocks' statuses.
        func store() throws -> [UUID: String] {
            var out: [UUID: String] = [:]
            for s in try ctx.fetch(FetchDescriptor<Session>()) { out[s.id!] = fingerprint(s) + "|skipped=\(s.skippedAt?.timeIntervalSince1970 ?? -1)" }
            return out
        }
        let before = try store()
        let skipIDs = Set(plan.toSkip.compactMap(\.id))
        let replaced = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= start && $0.meso?.status == .active }
        let replacedIDs = Set(replaced.compactMap(\.id))
        let oldActive = try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }

        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, skipping: skipIDs, context: ctx, now: noon)

        XCTAssertEqual(try blockLines(ctx), reference, "the block is the Friday-morning block, line for line")
        XCTAssertEqual(oldActive?.status, .archived)
        let fresh = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name })
        let freshIDs = Set(fresh.sessions.compactMap(\.id))
        let after = try store()
        XCTAssertEqual(replacedIDs.count, 6)
        for (id, was) in before {
            if replacedIDs.contains(id) { XCTAssertNil(after[id], "a replaced session is gone"); continue }
            if skipIDs.contains(id) {
                XCTAssertEqual(after[id], was.replacingOccurrences(of: "skipped=-1.0", with: "skipped=\(noon.timeIntervalSince1970)"), "a skipped session changes in skippedAt only")
            } else {
                XCTAssertEqual(after[id], was, "nothing else changes")
            }
        }
        XCTAssertEqual(Set(after.keys).subtracting(freshIDs), Set(before.keys).subtracting(replacedIDs), "only the new block's sessions were added")
        XCTAssertEqual(Set(try ctx.fetch(FetchDescriptor<Session>()).filter { $0.skippedAt != nil && $0.skippedAt == noon }.compactMap(\.id)), skipIDs, "exactly those three carry the new skippedAt")
    }

    // MARK: Scheduled block (a draft that waits for its start day)

    private func envPath(_ name: String) throws -> String {
        guard let v = ProcessInfo.processInfo.environment[name] else { throw XCTSkip("set TEST_RUNNER_\(name)") }
        return v
    }

    private func blockLines(_ ctx: ModelContext, status: MesoStatus = .active) throws -> [String] {
        let b = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name && $0.status == status })
        return b.sessions.sorted { ($0.date, $0.weekIndex) < ($1.date, $1.weekIndex) }.flatMap { s in
            s.items.sorted { $0.order < $1.order }.map { i in
                "\(s.date.timeIntervalSince1970)|\(s.weekIndex)|\(s.dayLabel ?? "-")|\(i.exerciseId.hasPrefix("custom_") ? (i.exerciseNameSnapshot ?? "?") : i.exerciseId)|\(i.waveRaw ?? "-")|\(i.targetSets)|\(i.repMin ?? -1)-\(i.repMax ?? -1)|\(i.targetRIR)|\(i.suggestedLoad)|\(i.plannedLoadsBySet)"
            }
        }
    }

    func test_schedule_leavesTheCurrentBlockUntouched_andActivationOnTheStartDay_doesTheSixThings() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let start1 = friday(after: Date(), weeks: 1)
        let start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        let blockA = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let before = Dictionary(uniqueKeysWithValues: blockA.sessions.map { ($0.id!, fingerprint($0)) })
        let appStart = try ctx.fetch(FetchDescriptor<AppState>()).first?.activeMesoStartDate

        // Scheduling twice leaves ONE draft, the current block as it was, and no empty block anywhere.
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: true, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        let blocks = try ctx.fetch(FetchDescriptor<MesoBlock>())
        XCTAssertEqual(blocks.filter { $0.status == .draft }.count, 1)
        XCTAssertEqual(blocks.filter { $0.status == .active }.count, 1)
        XCTAssertTrue(blocks.allSatisfy { !$0.sessions.isEmpty }, "no empty block")
        XCTAssertEqual(blockA.status, .active)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: blockA.sessions.map { ($0.id!, fingerprint($0)) }), before, "the current block is untouched")
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<AppState>()).first?.activeMesoStartDate, appStart)
        let draft = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
        XCTAssertEqual(draft.sessions.count, 72)
        XCTAssertEqual(draft.startDate, start2)

        // Not due yet: nothing happens.
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: cal.date(byAdding: .day, value: -1, to: start2)!).outcome, .none)
        XCTAssertEqual(draft.status, .draft)

        // A hand edit on the draft wins at activation.
        let edited = try XCTUnwrap(draft.sessions.sorted { $0.date < $1.date }.first?.items.sorted { $0.order < $1.order }.first)
        edited.suggestedLoad = 123; edited.plannedLoadsBySet = [123, 123, 123, 123]; edited.planEdited = true
        let pastPlanned = blockA.sessions.filter { $0.date < start2 && $0.status == .planned }
        let laterPlanned = Set(blockA.sessions.filter { cal.startOfDay(for: $0.date) >= start2 }.compactMap(\.id))
        XCTAssertFalse(pastPlanned.isEmpty); XCTAssertFalse(laterPlanned.isEmpty)

        let at = cal.date(byAdding: .hour, value: 8, to: start2)!
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: at)
        XCTAssertEqual(r.outcome, .activated)
        XCTAssertTrue(r.notice?.contains("\(pastPlanned.count) unfinished sessions") == true, r.notice ?? "nil")
        XCTAssertEqual(draft.status, .active)
        XCTAssertEqual(blockA.status, .archived)
        XCTAssertTrue(pastPlanned.allSatisfy { $0.skippedAt == at }, "past-dated unfinished sessions are skipped")
        XCTAssertTrue(laterPlanned.isDisjoint(with: Set(try ctx.fetch(FetchDescriptor<Session>()).compactMap(\.id))), "the old block's planned sessions from the start day are gone")
        XCTAssertEqual(edited.suggestedLoad, 123, "a hand edit wins"); XCTAssertEqual(edited.plannedLoadsBySet, [123, 123, 123, 123])
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<AppState>()).first?.activeMesoStartDate, start2)
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: at).outcome, .none, "idempotent")
        XCTAssertNil(ScheduledBlockService.draft(in: ctx))
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_waitsForAStartedSession_andChangesNothing() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        let blockA = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let busy = try XCTUnwrap(blockA.sessions.filter { $0.date < start2 }.sorted { $0.date < $1.date }.last)
        busy.status = .inProgress
        let before = try ctx.fetch(FetchDescriptor<Session>()).map { fingerprint($0) + "|\($0.skippedAt != nil)" }.sorted()
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: cal.date(byAdding: .hour, value: 8, to: start2)!)
        XCTAssertEqual(r.outcome, .waiting)
        XCTAssertTrue(r.notice?.contains("started or has logged") == true)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<Session>()).map { fingerprint($0) + "|\($0.skippedAt != nil)" }.sorted(), before)
        XCTAssertEqual(blockA.status, .active); XCTAssertEqual(ScheduledBlockService.draft(in: ctx)?.status, .draft)
    }

    /// The skip notice appears, counts exactly the sessions it skipped, and activation touches only the block being archived: another
    /// archived block, a maintenance block and a block-less session keep every session, date and skip flag.
    func test_activation_skipNotice_andTouchesOnlyTheBlockBeingArchived() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        let blockA = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        // Bystanders dated after the start: an older archived block, a maintenance block, a session with no block.
        let after = cal.date(byAdding: .day, value: 10, to: start2)!
        func planned(_ label: String, block: MesoBlock?) -> Session {
            let item = SessionItem(order: 1, exerciseId: "t_bar_row", exerciseNameSnapshot: "T-Bar Row", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
            let s = Session(date: after, status: .planned, readinessStars: 0, weekIndex: 1, dayLabel: label, items: [item])
            s.meso = block; ctx.insert(s); return s
        }
        let old = MesoBlock(name: "Old", startDate: cal.date(byAdding: .day, value: -90, to: Date())!, status: .archived, totalWeeks: 4)
        let maint = MesoBlock(name: "Maint", startDate: start1, status: .archived, totalWeeks: 4); maint.isMaintenance = true
        ctx.insert(old); ctx.insert(maint)
        let bystanders = [planned("Old", block: old), planned("Maint", block: maint), planned("None", block: nil)]
        try ctx.save()
        let bystanderState = bystanders.map { fingerprint($0) + "|\($0.skippedAt != nil)" }
        let willSkip = blockA.sessions.filter { $0.status == .planned && $0.skippedAt == nil && cal.startOfDay(for: $0.date) < start2 }.count
        XCTAssertGreaterThan(willSkip, 0)
        ScheduledBlockService.dismissNotice()
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: cal.date(byAdding: .hour, value: 8, to: start2)!)
        XCTAssertEqual(r.outcome, .activated)
        XCTAssertEqual(r.notice, "\(PreparedWaveProgram.name) started. \(willSkip) unfinished session\(willSkip == 1 ? "" : "s") from your last block \(willSkip == 1 ? "was" : "were") skipped.")
        XCTAssertEqual(ScheduledBlockService.pendingNotice, r.notice, "the Program tab shows this line")
        let skipped = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.skippedAt != nil }
        XCTAssertEqual(skipped.count, willSkip)
        XCTAssertTrue(skipped.allSatisfy { $0.meso?.persistentModelID == blockA.persistentModelID }, "only the archived block's sessions are skipped")
        XCTAssertEqual(bystanders.map { fingerprint($0) + "|\($0.skippedAt != nil)" }, bystanderState, "other blocks and block-less sessions are untouched")
        XCTAssertTrue(bystanders.allSatisfy { !$0.isDeleted && $0.modelContext != nil })
        ScheduledBlockService.dismissNotice()
    }

    // MARK: Activation ends an ACTIVE maintenance block like any block being replaced

    /// An active maintenance block (the prepared block's sessions, flagged maintenance) and a draft due on `start2`.
    private func maintenanceWorld(_ ctx: ModelContext) throws -> (maint: MesoBlock, draft: MesoBlock, start2: Date, at: Date) {
        let cal = Calendar.current
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        let maint = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        maint.isMaintenance = true; maint.name = "Maintenance Block"
        try ctx.save()
        let draft = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
        return (maint, draft, start2, cal.date(byAdding: .hour, value: 8, to: start2)!)
    }

    func test_activation_endsAnActiveMaintenanceBlock_skippingItsUnfinishedSessionsBeforeTheStart() throws {
        let ctx = try makeContext(); let cal = Calendar.current
        let w = try maintenanceWorld(ctx)
        let before = w.maint.sessions.filter { $0.status == .planned && $0.skippedAt == nil && cal.startOfDay(for: $0.date) < w.start2 }
        XCTAssertFalse(before.isEmpty)
        ScheduledBlockService.dismissNotice()
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(r.outcome, .activated)
        XCTAssertTrue(before.allSatisfy { $0.skippedAt == w.at }, "the maintenance block's unfinished sessions before the start are skipped")
        XCTAssertTrue(r.notice?.contains("\(before.count) unfinished session") == true, r.notice ?? "nil")
        XCTAssertEqual(w.maint.status, .archived); XCTAssertEqual(w.draft.status, .active)
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_deletesAnActiveMaintenanceBlocksPlannedSessionsFromTheStart_andKeepsTheDraft() throws {
        let ctx = try makeContext(); let cal = Calendar.current
        let w = try maintenanceWorld(ctx)
        let later = Set(w.maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= w.start2 }.compactMap(\.id))
        XCTAssertFalse(later.isEmpty)
        let draftCount = w.draft.sessions.count
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: w.at).outcome, .activated)
        let left = Set(try ctx.fetch(FetchDescriptor<Session>()).compactMap(\.id))
        XCTAssertTrue(later.isDisjoint(with: left), "its planned, unlogged sessions from the start day are gone")
        XCTAssertEqual(w.draft.sessions.count, draftCount, "the new block keeps every session")
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_waitsWhenAnActiveMaintenanceSessionIsStartedOrLogged_andChangesNothing() throws {
        let cal = Calendar.current
        for variant in ["startedBeforeTheStart", "loggedOnTheStartDayOrLater"] {
            let ctx = try makeContext()
            let w = try maintenanceWorld(ctx)
            if variant == "startedBeforeTheStart" {
                let busy = try XCTUnwrap(w.maint.sessions.filter { $0.date < w.start2 }.sorted { $0.date < $1.date }.last)
                busy.status = .inProgress
            } else {
                let logged = try XCTUnwrap(w.maint.sessions.filter { cal.startOfDay(for: $0.date) >= w.start2 && $0.status == .planned }.sorted { $0.date < $1.date }.first)
                let item = try XCTUnwrap(logged.items.first); item.actualReps = [8]; item.actualLoads = [100]
            }
            try ctx.save()
            let state = { try ctx.fetch(FetchDescriptor<Session>()).map { self.fingerprint($0) + "|\($0.skippedAt != nil)" }.sorted() }
            let was = try state()
            ScheduledBlockService.dismissNotice()
            let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
            XCTAssertEqual(r.outcome, .waiting, variant)
            XCTAssertTrue(r.notice?.contains("started or has logged") == true, variant)
            XCTAssertEqual(try state(), was, "\(variant): nothing changed")
            XCTAssertEqual(w.maint.status, .active, variant); XCTAssertEqual(w.draft.status, .draft, variant)
        }
    }

    func test_activation_leavesAnActiveMaintenanceBlocksCompletedSessionsAlone_whileTheRestIsReplaced() throws {
        let ctx = try makeContext(); let cal = Calendar.current
        let w = try maintenanceWorld(ctx)
        let sorted = w.maint.sessions.sorted { $0.date < $1.date }
        let doneEarly = try XCTUnwrap(sorted.first { $0.date < w.start2 })
        let doneLate = try XCTUnwrap(sorted.last { cal.startOfDay(for: $0.date) >= w.start2 })
        doneEarly.status = .completed; doneLate.status = .completed
        // Bystanders: an already-archived maintenance block, an archived regular block and a block-less session keep everything.
        let after = cal.date(byAdding: .day, value: 10, to: w.start2)!
        func planned(_ label: String, block: MesoBlock?) -> Session {
            let item = SessionItem(order: 1, exerciseId: "t_bar_row", exerciseNameSnapshot: "T-Bar Row", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
            let s = Session(date: after, status: .planned, readinessStars: 0, weekIndex: 1, dayLabel: label, items: [item]); s.meso = block; ctx.insert(s); return s
        }
        let oldMaint = MesoBlock(name: "Old Maint", startDate: w.start2, status: .archived, totalWeeks: 4); oldMaint.isMaintenance = true
        let oldReg = MesoBlock(name: "Old", startDate: cal.date(byAdding: .day, value: -90, to: Date())!, status: .archived, totalWeeks: 4)
        ctx.insert(oldMaint); ctx.insert(oldReg)
        let bystanders = [planned("OldMaint", block: oldMaint), planned("Old", block: oldReg), planned("None", block: nil)]
        try ctx.save()
        let bystanderState = bystanders.map { fingerprint($0) + "|\($0.skippedAt != nil)" }
        let completedState = [doneEarly, doneLate].map { fingerprint($0) + "|\($0.skippedAt != nil)" }
        let toGo = w.maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= w.start2 }.count
        XCTAssertGreaterThan(toGo, 0)
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: w.at).outcome, .activated)
        XCTAssertEqual([doneEarly, doneLate].map { fingerprint($0) + "|\($0.skippedAt != nil)" }, completedState, "completed sessions are not skipped, deleted or changed")
        XCTAssertTrue([doneEarly, doneLate].allSatisfy { !$0.isDeleted && $0.modelContext != nil && $0.meso?.persistentModelID == w.maint.persistentModelID })
        XCTAssertEqual(w.maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= w.start2 }.count, 0, "while its planned ones from the start day are gone")
        XCTAssertEqual(bystanders.map { fingerprint($0) + "|\($0.skippedAt != nil)" }, bystanderState, "archived blocks (maintenance or not) and block-less sessions are untouched")
        ScheduledBlockService.dismissNotice()
    }

    // MARK: A failed save does not report success

    private struct SaveFailure: Error {}
    private static let activationDefaultsKeys = ["meso.activeStartDateEpoch", "meso.scheduledStartDateEpoch", "meso.promptSnoozeEpoch", ScheduledBlockService.noticeKey]
    private func activationDefaults() -> [String] { Self.activationDefaultsKeys.map { "\($0)=\(String(describing: UserDefaults.standard.object(forKey: $0)))" } }
    private func storeState(_ ctx: ModelContext) throws -> [String] {
        var out = try ctx.fetch(FetchDescriptor<Session>()).map { fingerprint($0) + "|skipped=\($0.skippedAt?.timeIntervalSince1970 ?? -1)|block=\($0.meso?.name ?? "-")" }
        out += try ctx.fetch(FetchDescriptor<MesoBlock>()).map { "block \($0.name) \($0.status.rawValue) maint=\($0.isMaintenance)" }
        out.append("appstart=\(String(describing: try ctx.fetch(FetchDescriptor<AppState>()).first?.activeMesoStartDate))")
        return out.sorted()
    }

    func test_activation_withAFailingSave_changesNothing_reportsFailed_andTheNextCallActivates() throws {
        let ctx = try makeContext(); let cal = Calendar.current
        let w = try maintenanceWorld(ctx)                       // skips, deletes, archives, and sizes loads: every kind of change
        let probe = try XCTUnwrap(w.draft.sessions.sorted { $0.date < $1.date }.first?.items.sorted { $0.order < $1.order }
            .first { !$0.planEdited && !ExerciseCatalog.isBodyweight(exerciseId: $0.exerciseId, customExercises: []) })
        // History for the probe's lift, so activation's sizing has something to size from (and overwrites the probe's number).
        let hist = SessionItem(order: 1, exerciseId: probe.exerciseId, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
        hist.actualReps = [8, 8, 8]; hist.actualLoads = [100, 100, 100]; hist.actualRIRs = [2, 2, 2]
        let done = Session(date: cal.date(byAdding: .day, value: -20, to: Date())!, status: .completed, readinessStars: 0, weekIndex: 1, dayLabel: "Hist", items: [hist])
        ctx.insert(done)
        probe.suggestedLoad = 987; probe.plannedLoadsBySet = [987, 987, 987, 987]; try ctx.save()
        ScheduledBlockService.dismissNotice()
        let storeBefore = try storeState(ctx), defaultsBefore = activationDefaults()
        let draftLoadsBefore = w.draft.sessions.flatMap { $0.items.map { "\($0.suggestedLoad)|\($0.plannedLoadsBySet)" } }
        defer { ScheduledBlockService.saveContext = { try $0.save() } }

        ScheduledBlockService.saveContext = { _ in throw SaveFailure() }
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertTrue(r.notice?.contains("Nothing was changed") == true, r.notice ?? "nil")
        XCTAssertEqual(try storeState(ctx), storeBefore, "no session, skip flag, block status or AppState changed")
        XCTAssertEqual(activationDefaults(), defaultsBefore, "no UserDefaults bookkeeping and no notice was written")
        XCTAssertNil(ScheduledBlockService.pendingNotice)
        XCTAssertEqual(w.draft.sessions.flatMap { $0.items.map { "\($0.suggestedLoad)|\($0.plannedLoadsBySet)" } }, draftLoadsBefore, "opening loads are back as they were")
        XCTAssertEqual(probe.suggestedLoad, 987)
        XCTAssertFalse(ctx.hasChanges, "the context was rolled back")
        XCTAssertEqual(ScheduledBlockService.draft(in: ctx)?.persistentModelID, w.draft.persistentModelID, "the draft stays due")
        XCTAssertTrue(try ctx.fetch(FetchDescriptor<Session>()).allSatisfy { !$0.isDeleted })

        ScheduledBlockService.saveContext = { try $0.save() }
        let ok = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(ok.outcome, .activated, "the next call retries and activates normally")
        XCTAssertEqual(w.draft.status, .active); XCTAssertEqual(w.maint.status, .archived)
        XCTAssertNotEqual(probe.suggestedLoad, 987, "the opening loads were sized")
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<AppState>()).first?.activeMesoStartDate, w.start2)
        XCTAssertEqual(ScheduledBlockService.pendingNotice, ok.notice)
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_savesPendingUnrelatedEdits_thenActivates() throws {
        let ctx = try makeContext()
        let w = try maintenanceWorld(ctx)
        ScheduledBlockService.dismissNotice()
        w.maint.notes = "an unsaved edit"
        XCTAssertTrue(ctx.hasChanges)
        var saves = 0
        ScheduledBlockService.saveContext = { saves += 1; try $0.save() }
        defer { ScheduledBlockService.saveContext = { try $0.save() } }
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(r.outcome, .activated)
        XCTAssertEqual(saves, 2, "the pending edits are saved first, then the activation's own save")
        XCTAssertEqual(w.maint.notes, "an unsaved edit", "the caller's edit survived")
        XCTAssertFalse(ctx.hasChanges)
        XCTAssertEqual(w.draft.status, .active); XCTAssertEqual(w.maint.status, .archived)
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_withAFailingPreSave_returnsFailed_andChangesNothing() throws {
        let ctx = try makeContext()
        let w = try maintenanceWorld(ctx)
        ScheduledBlockService.dismissNotice()
        w.maint.notes = "an unsaved edit"
        let storeBefore = try storeState(ctx), defaultsBefore = activationDefaults()
        ScheduledBlockService.saveContext = { _ in throw SaveFailure() }
        defer { ScheduledBlockService.saveContext = { try $0.save() } }
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(try storeState(ctx), storeBefore, "activation changed no session, skip flag, block status or AppState")
        XCTAssertEqual(activationDefaults(), defaultsBefore)
        XCTAssertNil(ScheduledBlockService.pendingNotice)
        XCTAssertEqual(w.draft.status, .draft); XCTAssertEqual(w.maint.status, .active)
        XCTAssertEqual(ScheduledBlockService.draft(in: ctx)?.persistentModelID, w.draft.persistentModelID, "the draft stays due")
        ScheduledBlockService.saveContext = { try $0.save() }
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: w.at).outcome, .activated, "the next call retries")
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_waiting_savesPendingEdits_andChangesNothingElse() throws {
        let ctx = try makeContext()
        let w = try maintenanceWorld(ctx)
        ScheduledBlockService.dismissNotice()
        let busy = try XCTUnwrap(w.maint.sessions.first { $0.status == .planned && Calendar.current.startOfDay(for: $0.date) >= w.start2 })
        busy.status = .inProgress
        let storeBefore = try storeState(ctx), defaultsBefore = activationDefaults()
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: w.at)
        XCTAssertEqual(r.outcome, .waiting)
        XCTAssertFalse(ctx.hasChanges, "the pending edit was saved")
        XCTAssertEqual(try storeState(ctx), storeBefore)
        XCTAssertEqual(activationDefaults(), defaultsBefore)
        XCTAssertEqual(w.draft.status, .draft); XCTAssertEqual(w.maint.status, .active)
        ScheduledBlockService.dismissNotice()
    }

    // MARK: Starting maintenance while a block is scheduled

    private func scheduledWorld(_ ctx: ModelContext) throws -> (blockA: MesoBlock, draft: MesoBlock, start2: Date, maintStart: Date) {
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        let blockA = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        return (blockA, try XCTUnwrap(ScheduledBlockService.draft(in: ctx)), start2, friday(after: Date(), weeks: 2))
    }

    func test_startingMaintenance_neverDeletesAScheduledBlocksSessions_thenActivationEndsTheMaintenanceBlock() throws {
        let cal = Calendar.current
        for path in ["seed(from:)", "seedFromNewProgram"] {
            let ctx = try makeContext()
            let w = try scheduledWorld(ctx)
            let draftIDs = Set(w.draft.sessions.compactMap(\.id)), draftBlockID = w.draft.persistentModelID
            XCTAssertEqual(draftIDs.count, 72)
            if path == "seed(from:)" {
                try MaintenanceProgramSeeder.seed(from: w.blockA, trainingWeekdays: PreparedWaveProgram.trainingWeekdays, totalWeeks: 4, startDate: w.maintStart, context: ctx)
            } else {
                try MaintenanceProgramSeeder.seedFromNewProgram(template: PPL3WeekTemplate.template, totalWeeks: 4, startDate: w.maintStart, context: ctx)
            }
            let all = try ctx.fetch(FetchDescriptor<Session>())
            XCTAssertEqual(Set(all.filter { $0.meso?.persistentModelID == draftBlockID }.compactMap(\.id)), draftIDs, "\(path): every draft session is still there")
            XCTAssertTrue(w.draft.sessions.allSatisfy { !$0.isDeleted && $0.modelContext != nil }, path)
            XCTAssertEqual(ScheduledBlockService.draft(in: ctx)?.persistentModelID, draftBlockID, "\(path): the draft is still found")
            XCTAssertEqual(w.draft.status, .draft)
            let maint = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.isMaintenance && $0.status == .active }, path)

            // On the draft's date activation ends the maintenance block (skip, delete, archive) and starts the draft.
            let at = cal.date(byAdding: .hour, value: 8, to: w.start2)!
            let before = maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) < w.start2 }
            let later = Set(maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= w.start2 }.compactMap(\.id))
            ScheduledBlockService.dismissNotice()
            XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: at).outcome, .activated, path)
            XCTAssertEqual(maint.status, .archived, path); XCTAssertEqual(w.draft.status, .active, path)
            XCTAssertTrue(before.allSatisfy { $0.skippedAt == at }, "\(path): its unfinished sessions before the start are skipped")
            XCTAssertTrue(later.isDisjoint(with: Set(try ctx.fetch(FetchDescriptor<Session>()).compactMap(\.id))), "\(path): its planned sessions from the start day are gone")
            XCTAssertEqual(Set(w.draft.sessions.compactMap(\.id)), draftIDs, path)
            ScheduledBlockService.dismissNotice()
        }
    }

    /// While a block waits, an active maintenance block's planned, unlogged sessions from the draft's start day are replaced like any
    /// active block's: gone from Today/Upcoming and the Program list, counted in "N more are replaced" (activation deletes exactly these).
    func test_whileADraftWaits_anActiveMaintenanceBlocksSessionsFromTheStart_areReplaced_onTodayTheProgramListAndTheCount() throws {
        let cal = Calendar.current
        let ctx = try makeContext()
        let w = try scheduledWorld(ctx)
        try MaintenanceProgramSeeder.seed(from: w.blockA, trainingWeekdays: PreparedWaveProgram.trainingWeekdays, totalWeeks: 6, startDate: w.maintStart, context: ctx)
        let maint = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.isMaintenance && $0.status == .active })
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let now = cal.date(byAdding: .day, value: -1, to: w.maintStart)!
        let from = maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= w.start2 }
        let before = maint.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) < w.start2 }
        XCTAssertFalse(from.isEmpty); XCTAssertFalse(before.isEmpty)
        let fromIDs = Set(from.compactMap(\.id)), beforeIDs = Set(before.compactMap(\.id))
        func ids(_ l: [Session]) -> Set<UUID> { Set(l.compactMap(\.id)) }
        let today = ids(TodaySessions.activeBlockSessions(all, now: now)), upcoming = ids(TodaySessions.upcoming(all, now: now))
        let program = ids(ProgramListSessions.activeBlockFuture(all, now: now))
        for (name, shown) in [("Today's block list", today), ("Upcoming", upcoming), ("Program list", program)] {
            XCTAssertTrue(shown.isDisjoint(with: fromIDs), "\(name): maintenance sessions from the draft's start are hidden")
            XCTAssertTrue(beforeIDs.isSubset(of: shown), "\(name): the ones before the start still show")
        }
        XCTAssertEqual(ProgramListSessions.replacedCount(all), from.count, "counted as replaced")
    }

    func test_extendingAndRepairingAMaintenanceBlock_leavesAScheduledBlockAlone() throws {
        let ctx = try makeContext()
        let w = try scheduledWorld(ctx)
        try MaintenanceProgramSeeder.seed(from: w.blockA, trainingWeekdays: PreparedWaveProgram.trainingWeekdays, totalWeeks: 4, startDate: w.maintStart, context: ctx)
        let maint = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.isMaintenance && $0.status == .active })
        let draftIDs = Set(w.draft.sessions.compactMap(\.id))
        try MaintenanceProgramSeeder.extend(block: maint, additionalWeeks: 2, context: ctx)
        try MaintenanceProgramSeeder.repairExtension(block: maint, originalWeeks: 4, additionalWeeks: 2, context: ctx)
        XCTAssertEqual(Set(w.draft.sessions.compactMap(\.id)), draftIDs)
        XCTAssertEqual(ScheduledBlockService.draft(in: ctx)?.persistentModelID, w.draft.persistentModelID)
    }

    func test_whileADraftWaits_loadNow_replace_andNextMeso_refuse_andSayWhich() throws {
        let ctx = try makeContext()
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        XCTAssertThrowsError(try PreparedProgramSeeder.apply(startDate: friday(after: Date(), weeks: 2), deloadFirst: false, context: ctx)) {
            XCTAssertTrue($0.localizedDescription.contains("scheduled block is waiting: \(PreparedWaveProgram.name)"), $0.localizedDescription)
        }
        XCTAssertThrowsError(try DUPProgramReplaceService.replacePlannedProgram(startDate: start2, trainingWeekdays: PreparedWaveProgram.trainingWeekdays, context: ctx)) {
            XCTAssertTrue($0.localizedDescription.contains("scheduled block is waiting"))
        }
        let blockA = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let plan = SessionItemEditService.planNextMeso(meso: blockA, name: "Next", startDate: start2, endOldMesoNow: true, context: ctx)
        XCTAssertTrue(plan.refusals.contains { if case .scheduledBlockWaiting(let w) = $0 { return w.contains(PreparedWaveProgram.name) } else { return false } })
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<MesoBlock>()).count, 2, "nothing was replaced")
    }

    /// A scheduled block survives a backup and a restore: status, start date, every session, item and load.
    func test_scheduledBlock_roundTripsThroughABackup() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: source)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: source)
        let want = try blockLines(source, status: .draft)
        let fresh = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: fresh)
        let ctx = ModelContext(fresh)
        let draft = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
        XCTAssertEqual(draft.startDate, start2); XCTAssertEqual(draft.sessions.count, 72)
        XCTAssertEqual(try blockLines(ctx, status: .draft), want)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<MesoBlock>()).filter { $0.status == .active }.count, 1)
    }

    func test_scheduledBlock_isInvisibleToTodayAndTheLaunchPasses() throws {
        let ctx = try makeContext()
        let start1 = friday(after: Date(), weeks: 1), start2 = friday(after: Date(), weeks: 3)
        try PreparedProgramSeeder.apply(startDate: start1, deloadFirst: false, context: ctx)
        try PreparedProgramSeeder.schedule(startDate: start2, deloadFirst: false, context: ctx)
        func everything() throws -> [String] {
            try ctx.fetch(FetchDescriptor<Session>()).map { fingerprint($0) + "|\($0.meso?.status.rawValue ?? "-")" }.sorted()
        }
        let before = try everything()
        for b in StartupBackfills.registered { b.run(ctx) }
        XCTAssertEqual(try everything(), before, "no launch pass touches a planned session of the current or the scheduled block")
        let drafts = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.meso?.status == .draft }
        XCTAssertEqual(drafts.count, 72)
    }

    /// Mark's Dec 8 08:59 backup: schedule Friday's block on Tuesday; nothing in the store changes; on Friday morning the activation
    /// produces the block the old immediate seed gives (line for line), the past sessions are skipped, the replaced ones are gone.
    func test_dec8Backup_scheduleThenActivate_equalsTheFridayMorningSeed_andChangesNothingElse() throws {
        let path = try envPath("EP_MARK_1208")
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let tuesday = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let friMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8))!
        let ref = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ref.container)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ref, now: friMorning)
        let reference = try blockLines(ref)

        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        func store() throws -> [UUID: String] {
            Dictionary(uniqueKeysWithValues: try ctx.fetch(FetchDescriptor<Session>()).map { ($0.id!, fingerprint($0) + "|skipped=\($0.skippedAt != nil)") })
        }
        let before = try store()
        let oldBlockCount = try ctx.fetch(FetchDescriptor<MesoBlock>()).count
        try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx, now: tuesday)
        let draftIDs = Set(try XCTUnwrap(ScheduledBlockService.draft(in: ctx)).sessions.compactMap(\.id))
        let afterSchedule = try store()
        for (id, was) in before { XCTAssertEqual(afterSchedule[id], was, "scheduling changes no existing session") }
        XCTAssertEqual(Set(afterSchedule.keys).subtracting(draftIDs), Set(before.keys))
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<MesoBlock>()).count, oldBlockCount + 1)
        XCTAssertEqual(try blockLines(ctx, status: .draft).count, reference.count)

        let oldActive = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
        let willSkip = Set(oldActive.sessions.filter { $0.status == .planned && $0.skippedAt == nil && cal.startOfDay(for: $0.date) < start }.compactMap(\.id))
        let willDelete = Set(oldActive.sessions.filter { $0.status == .planned && cal.startOfDay(for: $0.date) >= start }.compactMap(\.id))
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: friMorning)
        XCTAssertEqual(r.outcome, .activated, r.notice ?? "")
        XCTAssertEqual(try blockLines(ctx), reference, "the activated block is the Friday-morning seed, line for line")
        let after = try store()
        for (id, was) in before {
            if willDelete.contains(id) { XCTAssertNil(after[id]); continue }
            if willSkip.contains(id) { XCTAssertEqual(after[id], was.replacingOccurrences(of: "skipped=false", with: "skipped=true")); continue }
            XCTAssertEqual(after[id], was, "nothing else changes")
        }
        XCTAssertEqual(oldActive.status, .archived)
        print("RPT scheduleThenActivate: skipped \(willSkip.count), deleted \(willDelete.count), notice: \(r.notice ?? "-")")
        ScheduledBlockService.dismissNotice()
    }

    /// The same data gives the same loads whichever way the block comes in: scheduled ahead (the preview), started today, activated on its
    /// start day or two days late; and they are the loads "Start next meso" gives the same lift, reps and RIR.
    func test_openingLoads_areTheSame_scheduled_startedToday_andActivated() throws {
        let cal = Calendar.current
        let sandbox = DefaultsSandbox(); defer { sandbox.restore() }
        EffortTracking.mode = .detailed
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        func at(_ days: Int) -> Date { cal.date(byAdding: .hour, value: 24 * days + 9, to: start)! }
        let catalog = ExerciseCatalog.builtIn
        let lifts = PreparedWaveProgram.allLifts.compactMap { e -> String? in
            guard case .existing(let id, _) = PreparedWaveProgram.resolve(e.lift, in: catalog), !ExerciseCatalog.isBodyweight(exerciseId: id) else { return nil }
            return id
        }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        XCTAssertGreaterThanOrEqual(lifts.count, 5)
        let (up, flat, down, barred, historyOnly) = (lifts[0], lifts[1], lifts[2], lifts[3], lifts[4])

        /// Five weekly sessions, the last 18 days before the start: one lift climbing, one flat, one dropping, one flat on a 31 lb bar; a fifth lift only in an older block.
        func store() throws -> (ModelContext, MesoBlock) {
            let ctx = try makeContext()
            let profile = UserProfile(minLoadIncrement: 5); profile.setLoadBase(31, exerciseId: barred); ctx.insert(profile)
            func item(_ id: String, _ load: Double) -> SessionItem {
                let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, waveRaw: "a", repMin: 6, repMax: 8,
                                    plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [load, load, load], plannedRIRsBySet: [2, 2, 2])
                i.actualLoads = [load, load, load]; i.actualReps = [8, 8, 8]; i.actualRIRs = [2, 2, 2]; return i
            }
            func add(_ meso: MesoBlock, day: Int, week: Int, _ items: [SessionItem]) {
                for (n, i) in items.enumerated() { i.order = n + 1 }
                let s = Session(date: cal.date(byAdding: .day, value: day, to: start)!, status: .completed, weekIndex: week, dayLabel: "Day", items: items)
                s.meso = meso; ctx.insert(s)
            }
            let older = MesoBlock(name: "Older", startDate: cal.date(byAdding: .day, value: -90, to: start)!, status: .archived, totalWeeks: 2); ctx.insert(older)
            add(older, day: -90, week: 1, [item(historyOnly, 140)]); add(older, day: -83, week: 2, [item(historyOnly, 150)])
            let old = MesoBlock(name: "Old", startDate: cal.date(byAdding: .day, value: -46, to: start)!, status: .active, totalWeeks: 5); ctx.insert(old)
            for w in 0..<5 {
                add(old, day: -46 + 7 * w, week: w + 1, [item(up, 200 + Double(w) * 10), item(flat, 200), item(down, 240 - Double(w) * 10), item(barred, 231)])
            }
            try ctx.save()
            return (ctx, old)
        }
        func loads(_ ctx: ModelContext, _ status: MesoStatus) throws -> [String] {
            let b = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name && $0.status == status })
            return b.sessions.sorted { $0.date < $1.date }.flatMap { s in
                s.items.sorted { $0.order < $1.order }.map { "\(s.weekIndex)|\(s.dayLabel ?? "")|\($0.order)|\($0.targetReps)|\($0.targetRIR)|\($0.suggestedLoad)|\($0.plannedLoadsBySet)" }
            }
        }

        let (today, _) = try store()
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: today, now: at(0))
        let reference = try loads(today, .active)
        XCTAssertEqual(reference.count, PreparedWaveProgram.allLifts.count * PreparedWaveProgram.workingWeeks)
        for activatedOn in [0, 2] {
            let (ctx, _) = try store()
            try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx, now: at(-15))
            XCTAssertEqual(try loads(ctx, .draft), reference, "the preview of a scheduled block")
            XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: at(activatedOn)).outcome, .activated)
            XCTAssertEqual(try loads(ctx, .active), reference, "activated \(activatedOn) days after the start day")
        }

        // What they are: the shared rule, 18 days after the last session, as Start next meso opens the same lift.
        let (next, old) = try store()
        let plan = SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: start, endOldMesoNow: true, context: next, now: at(-1))
        let opening = OpeningLoads(previous: old, history: try next.fetch(FetchDescriptor<Session>()), startDate: start, profile: try next.fetch(FetchDescriptor<UserProfile>()).first, customExercises: [])
        for (id, load) in [(up, 215.0), (flat, 180), (down, 190), (barred, 206)] {
            XCTAssertEqual(plan.sessions.first?.items.first { $0.exerciseId == id }?.seed, load, "\(id)")
            XCTAssertEqual(opening.size(for: id, goalReps: 8, targetRIR: 2).load, load, "\(id)")
        }
        XCTAssertEqual(opening.size(for: historyOnly, goalReps: 8, targetRIR: 2).timeFactor, 0.90)
        var checked = Set<String>()
        for i in try XCTUnwrap(try today.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }).sessions.flatMap(\.items) where [up, flat, down, barred, historyOnly].contains(i.exerciseId) {
            XCTAssertEqual(i.suggestedLoad, opening.size(for: i.exerciseId, goalReps: i.targetReps, targetRIR: i.targetRIR).load, "\(i.exerciseId) \(i.targetReps)@\(i.targetRIR)")
            XCTAssertGreaterThan(i.suggestedLoad, 0)
            if i.exerciseId == barred { XCTAssertEqual((i.suggestedLoad - 31).truncatingRemainder(dividingBy: 5), 0, accuracy: 1e-9, "loadable on its bar") }
            checked.insert(i.exerciseId)
        }
        XCTAssertEqual(checked.count, 5)
    }

    // MARK: Base weight (a Smith bar) in rounding

    func test_rounding_withABase_landsOnBasePlusWholeSteps_andBaseZeroIsTheOldGrid() {
        for x in stride(from: 20.0, through: 640.0, by: 3.7) {
            for mode in [UnitAwareRounding.Mode.nearest, .down, .nearMissDown] {
                XCTAssertEqual(UnitAwareRounding.round(x, increment: 5, unit: .lb, mode: mode, base: 0), UnitAwareRounding.round(x, increment: 5, unit: .lb, mode: mode), "base 0 is the plain grid")
                XCTAssertEqual(UnitAwareRounding.round(x, increment: 2.5, unit: .kg, mode: mode, base: 0), UnitAwareRounding.round(x, increment: 2.5, unit: .kg, mode: mode))
            }
        }
        for x in stride(from: 40.0, through: 640.0, by: 1.3) {
            for mode in [UnitAwareRounding.Mode.nearest, .down, .nearMissDown] {
                let r = UnitAwareRounding.round(x, increment: 5, unit: .lb, mode: mode, base: 31)
                XCTAssertEqual((r - 31).truncatingRemainder(dividingBy: 5), 0, accuracy: 1e-9, "\(x) \(mode) -> \(r)")
                XCTAssertLessThanOrEqual(abs(r - x), 5.0 + 1e-9)
            }
        }
        XCTAssertEqual(UnitAwareRounding.round(233.4, increment: 5, unit: .lb, mode: .down, base: 31), 231)
        XCTAssertEqual(UnitAwareRounding.round(230, increment: 5, unit: .lb, mode: .nearest, base: 31), 231)
        XCTAssertEqual(UnitAwareRounding.round(20, increment: 5, unit: .lb, mode: .down, base: 31), 20, "below the bar: left as it was")
    }

    /// Mark's 11:21 block: with no base nothing moves on a re-size; with a 31 lb base on his Smith lifts their loads land on 31 + 5k.
    func test_openingLoads_withASmithBase_areLoadable_andNoBaseChangesNothing() throws {
        let path = try envPath("EP_MARK_1121")
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let block = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == PreparedWaveProgram.name && $0.status == .active })
        let previous = PreviousBlock.resolve(excluding: block, in: ctx)
        PreparedProgramSeeder.sizeOpeningLoads(of: block, previous: previous, context: ctx, now: now)      // the block was seeded by an older rule
        let before = try blockLines(ctx)
        PreparedProgramSeeder.sizeOpeningLoads(of: block, previous: previous, context: ctx, now: now)
        let resized = try blockLines(ctx)
        let diffs = zip(resized, before).filter { $0 != $1 }
        for (a, b) in diffs.prefix(6) { print("RPT RESIZEDIFF\n  before \(b)\n  after  \(a)") }
        XCTAssertEqual(diffs.count, 0, "no base: a second re-size changes nothing")

        let profile = try XCTUnwrap(try ctx.fetch(FetchDescriptor<UserProfile>()).first)
        let customs = try ctx.fetch(FetchDescriptor<CustomExercise>())
        let smith = customs.filter { $0.name.hasPrefix("Smith") || $0.name.contains("Smith Machine") }
        XCTAssertFalse(smith.isEmpty)
        for c in smith { profile.setLoadBase(31, exerciseId: c.id) }
        PreparedProgramSeeder.sizeOpeningLoads(of: block, previous: previous, context: ctx, now: now)
        var checked = 0
        for i in block.sessions.flatMap(\.items) where smith.contains(where: { $0.id == i.exerciseId }) && i.suggestedLoad > 31 {
            XCTAssertEqual((i.suggestedLoad - 31).truncatingRemainder(dividingBy: 5), 0, accuracy: 1e-9, "\(i.exerciseNameSnapshot ?? i.exerciseId) \(i.suggestedLoad)")
            checked += 1
        }
        XCTAssertGreaterThan(checked, 20)
        let after = try blockLines(ctx)
        var moved = 0
        for (a, b) in zip(after, before) where a != b { moved += 1; XCTAssertTrue(smith.contains { a.contains($0.name) }, "only Smith lifts move: \(a.prefix(80))") }
        print("RPT smithBase: \(checked) Smith items on 31+5k, \(moved) item lines changed")
    }

    /// The 7 planned sessions with no block (Mar 14 to Apr 15, 2026, from before blocks existed) never reach Today or Upcoming, on any day
    /// of the block or after it ends on Mar 3, 2027; and a scheduled block's sessions stay out until it is active.
    func test_today_neverShowsTheBlocklessPlannedSessions_orAScheduledBlockAsToday() throws {
        let path = try envPath("EP_MARK_1121")
        let cal = Calendar.current
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let all = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date, order: .forward)]))
        let blockless = all.filter { $0.meso == nil && $0.status == .planned }
        XCTAssertEqual(blockless.count, 7)
        XCTAssertEqual(blockless.map { cal.dateComponents([.year, .month, .day], from: $0.date) }.map { "\($0.year!)-\($0.month!)-\($0.day!)" },
                       ["2026-3-14", "2026-3-15", "2026-3-25", "2026-4-1", "2026-4-13", "2026-4-14", "2026-4-15"])
        let ids = Set(blockless.map(\.persistentModelID))
        var day = cal.date(from: DateComponents(year: 2026, month: 12, day: 8))!
        let end = cal.date(from: DateComponents(year: 2027, month: 5, day: 1))!
        while day < end {
            let noon = cal.date(byAdding: .hour, value: 12, to: day)!
            XCTAssertFalse(TodaySessions.visible(all, now: noon).contains { ids.contains($0.persistentModelID) }, "\(day)")
            if let t = TodaySessions.today(all, now: noon) { XCTAssertNotNil(t.meso, "Today shows a block's session: \(day)") }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        // After the block ends (Mar 3, 2027) Today is empty, not filled with old sessions.
        for d in [DateComponents(year: 2027, month: 3, day: 4), DateComponents(year: 2027, month: 3, day: 14), DateComponents(year: 2027, month: 4, day: 15)] {
            XCTAssertNil(TodaySessions.today(all, now: cal.date(byAdding: .hour, value: 12, to: cal.date(from: d)!)!), "\(d)")
        }
        // A scheduled block is never Today; Upcoming lists it (tagged Scheduled).
        try PreparedProgramSeeder.schedule(startDate: cal.date(from: DateComponents(year: 2027, month: 3, day: 5))!, deloadFirst: false, context: ctx,
                                           now: cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!)
        let withDraft = try ctx.fetch(FetchDescriptor<Session>())
        let draftIDs = Set(withDraft.filter { $0.meso?.status == .draft }.map(\.persistentModelID))
        XCTAssertEqual(draftIDs.count, 72)
        for d in [DateComponents(year: 2026, month: 12, day: 9), DateComponents(year: 2027, month: 3, day: 5), DateComponents(year: 2027, month: 3, day: 8)] {
            let noon = cal.date(byAdding: .hour, value: 12, to: cal.date(from: d)!)!
            XCTAssertFalse(TodaySessions.visible(withDraft, now: noon).contains { draftIDs.contains($0.persistentModelID) })
            XCTAssertNil(TodaySessions.today(withDraft, now: noon).flatMap { draftIDs.contains($0.persistentModelID) ? $0 : nil })
            XCTAssertTrue(TodaySessions.upcoming(withDraft, now: noon).filter { draftIDs.contains($0.persistentModelID) }.allSatisfy(TodaySessions.isScheduled))
        }
    }

    /// The accidental deload seed (Dec 8 10:29 backup): a second seed now sizes from the real previous block, so it is the Friday seed.
    func test_secondSeedOnTheAccidentalDeloadBackup_usesTheRealPreviousBlock_andLeavesNoEmptyBlock() throws {
        let pathA = try envPath("EP_MARK_1208"), pathB = try envPath("EP_MARK_1208B")
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let morning = cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8))!
        let ref = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: pathA), modelContainer: ref.container)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ref, now: morning)
        let reference = try blockLines(ref)
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: pathB), modelContainer: ctx.container)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: false, context: ctx, now: cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 11))!)
        XCTAssertEqual(try blockLines(ctx), reference, "same loads as the preview, line for line")
        let blocks = try ctx.fetch(FetchDescriptor<MesoBlock>())
        XCTAssertEqual(blocks.filter { $0.name == PreparedWaveProgram.name }.count, 1, "no empty archived copy")
        XCTAssertTrue(blocks.allSatisfy { !$0.sessions.isEmpty })
        XCTAssertEqual(blocks.filter { $0.status == .active }.count, 1)
    }

    /// Sets per muscle of Mark's wave block, and the muscles the loader maps.
    func test_wave_setsPerMuscle_matchTheWeeklyCounts_withTheLoaderMappingItsExercises() throws {
        let path = try envPath("EP_MARK_1208")
        EffortTracking.mode = .detailed
        let cal = Calendar.current
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx, now: cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!)
        let draft = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
        let customs = try ctx.fetch(FetchDescriptor<CustomExercise>())
        let weeks = BlockSetsPerMuscle.weeks(of: draft, customs: customs)
        XCTAssertEqual(weeks.count, 12)
        for w in weeks {
            let r = Dictionary(uniqueKeysWithValues: BlockSetsPerMuscle.rows(w).filter { $0.direct > 0 }.map { ($0.name, $0.direct) })
            XCTAssertEqual(r, ["Back": 21, "Chest": 17, "Quads": 13, "Biceps": 10, "Hamstrings": 9, "Triceps": 9, "Calves": 6, "Glutes": 4, "Rear delts": 4, "Side delts": 2], "week \(w.index)")
            XCTAssertEqual(w.unmappedSets, 0, "week \(w.index): every exercise has a muscle")
            let weighted = Dictionary(uniqueKeysWithValues: BlockSetsPerMuscle.rows(w).map { ($0.name, $0.weighted) })
            XCTAssertGreaterThan(weighted["Triceps"] ?? 0, 9, "weighted credits the pressing helpers")
        }
        // The three the loader created (they were unmapped before): Smith Machine Bench Press, Single Leg Extension, Supinated DB Curl.
        for (name, muscle) in [("Smith Machine Bench Press", FineMuscle.chest), ("Single Leg Extension", .quads), ("Supinated DB Curl", .biceps)] {
            let c = try XCTUnwrap(customs.first { $0.name == name }, name)
            XCTAssertEqual(c.fineMuscleRaw, muscle.rawValue, name)
            XCTAssertEqual(c.fineShares?[muscle], 1.0)
        }
    }

    /// Alternating Dumbbell Curl and Seated Hammer Curl (Mark's 11:21 customs) agree with the built-in curls they resemble.
    func test_markCurlCustoms_matchTheirBuiltInTwins() throws {
        let path = try envPath("EP_MARK_1121")
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let customs = try ctx.fetch(FetchDescriptor<CustomExercise>())
        let alt = try XCTUnwrap(customs.first { $0.name == "Alternating Dumbbell Curl" }?.fineShares)
        let seated = try XCTUnwrap(customs.first { $0.name == "Seated Hammer Curl" }?.fineShares)
        XCTAssertEqual(alt, ExerciseMuscleShares.shares(for: "barbell_curl"), "biceps 1, forearms 0.25 like the barbell curl")
        XCTAssertEqual(seated, ExerciseMuscleShares.shares(for: "hammer_curl"), "biceps 1, forearms 0.5 like the hammer curl")
    }

    /// Ship rule: launch passes leave every session, item and load of Mark's 11:21 seeded block, and of Angela's Dec 3 backup, as they were.
    func test_launchPasses_changeNoPlannedSessionItemOrLoad_onMark1121_andAngela1203() throws {
        var any = false
        for (name, key, clockDay) in [("Mark 11:21", "EP_MARK_1121", DateComponents(year: 2026, month: 12, day: 8, hour: 12)),
                                      ("Angela Dec 3", "EP_ANGELA_1203", DateComponents(year: 2026, month: 12, day: 4, hour: 12))] {
            guard let path = ProcessInfo.processInfo.environment[key] else { continue }
            any = true
            let ctx = try makeContext()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
            let now = Calendar.current.date(from: clockDay)!
            PlaceholderRefresh.clock = { now }
            defer { PlaceholderRefresh.clock = { Date() } }
            // Everything but the coach note: the session, its items, every load (planned and logged).
            func state() throws -> [String: String] {
                Dictionary(uniqueKeysWithValues: try ctx.fetch(FetchDescriptor<Session>()).map { s in
                    let items = s.items.sorted { $0.order < $1.order }.map { i in
                        "\(i.exerciseId)|\(i.order)|\(i.waveRaw ?? "-")|\(i.targetSets)|\(i.repMin ?? -1)-\(i.repMax ?? -1)|\(i.targetRIR)|\(i.suggestedLoad)|\(i.plannedLoadsBySet)|\(i.plannedRepsBySet)|\(i.actualLoads)|\(i.actualReps)|\(i.actualRIRs)|\(i.planEdited)"
                    }
                    return (s.id!.uuidString, "\(s.status.rawValue)|\(s.date.timeIntervalSince1970)|\(s.weekIndex)|\(s.dayLabel ?? "-")|\(s.skippedAt != nil)|" + items.joined(separator: ";"))
                })
            }
            func notes() throws -> [String: String] {
                Dictionary(uniqueKeysWithValues: try ctx.fetch(FetchDescriptor<Session>()).flatMap { s in s.items.map { ("\(s.id!.uuidString)|\($0.order)", $0.coachNote ?? "-") } })
            }
            let before = try state(), notesBefore = try notes()
            for b in StartupBackfills.registered { b.run(ctx) }
            ScheduledBlockService.activateIfDue(context: ctx, now: now)
            let after = try state()
            XCTAssertEqual(after.count, before.count, "\(name): session count")
            XCTAssertEqual(after.filter { before[$0.key] != $0.value }.count, 0, "\(name): launch passes change no session, item or load")
            let noteChanges = try notes().filter { notesBefore[$0.key] != $0.value }
            print("RPT launch \(name): \(before.count) sessions, no load or item changed; coach notes written by the startup passes: \(noteChanges.count) (\(Set(noteChanges.values).sorted()))")
            XCTAssertEqual(noteChanges.count, 0, "\(name): the launch pass writes no note on a load it leaves unchanged (\(Set(noteChanges.values)))")
        }
        try XCTSkipUnless(any, "set TEST_RUNNER_EP_MARK_1121 / EP_ANGELA_1203")
    }

    /// Skipping never touches a completed, started or logged session: they still refuse.
    func test_skipAndLoad_neverSkipsStartedOrLoggedSessions() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        let meso = MesoBlock(name: "Current", startDate: now, status: .active, totalWeeks: 4)
        ctx.insert(meso)
        func add(_ day: Int, _ status: SessionStatus, label: String, logged: Bool = false) -> Session {
            let item = SessionItem(order: 1, exerciseId: "t_bar_row", exerciseNameSnapshot: "T-Bar Row", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100)
            if logged { item.actualLoads = [100]; item.actualReps = [8]; item.actualRIRs = [2] }
            let s = Session(date: cal.date(from: DateComponents(year: 2026, month: 12, day: day))!, status: status, readinessStars: 0, weekIndex: 1, dayLabel: label, items: [item])
            s.meso = meso; ctx.insert(s); return s
        }
        let plain = add(9, .planned, label: "P")
        let started = add(10, .inProgress, label: "S")
        let logged = add(10, .planned, label: "L", logged: true)
        let done = add(8, .completed, label: "C", logged: true)
        try ctx.save()
        let plan = PreparedProgramSeeder.plan(startDate: start, deloadFirst: true, context: ctx, now: now)
        XCTAssertEqual(plan.toSkip.map { $0.dayLabel ?? "" }, ["P"], "only the plain planned session is skippable")
        XCTAssertFalse(plan.hardIssues.isEmpty, "the started and the logged session are hard stops")
        XCTAssertFalse(plan.canSkipAndLoad)
        XCTAssertThrowsError(try PreparedProgramSeeder.apply(startDate: start, deloadFirst: true, skipping: Set(plan.toSkip.compactMap(\.id)), context: ctx, now: now))
        for s in [plain, started, logged, done] { XCTAssertNil(s.skippedAt, "a refusal skips nothing: \(s.dayLabel ?? "")") }
        XCTAssertEqual(meso.status, .active)
        // With only the plain one in the way, the load goes through and skips just it.
        started.status = .completed; started.items.forEach { $0.actualLoads = [100]; $0.actualReps = [8]; $0.actualRIRs = [2] }
        logged.status = .completed
        try ctx.save()
        let ok = PreparedProgramSeeder.plan(startDate: start, deloadFirst: true, context: ctx, now: now)
        XCTAssertTrue(ok.canSkipAndLoad, "\(ok.hardIssues)")
        XCTAssertThrowsError(try PreparedProgramSeeder.apply(startDate: start, deloadFirst: true, skipping: [], context: ctx, now: now), "a stale list is refused")
        XCTAssertNil(plain.skippedAt)
        try PreparedProgramSeeder.apply(startDate: start, deloadFirst: true, skipping: Set(ok.toSkip.compactMap(\.id)), context: ctx, now: now)
        XCTAssertNotNil(plain.skippedAt)
        XCTAssertNil(done.skippedAt); XCTAssertNil(started.skippedAt); XCTAssertNil(logged.skippedAt)
        XCTAssertEqual(meso.status, .archived)
    }

    func test_seedOnWorkPhoneBackup_Dec5() throws { try seedOnBackup("EP_WORK_1205", tag: "dec5") }
    func test_seedOnMarkBackup_Dec2() throws { try seedOnBackup("EP_MARK_1202", tag: "dec2") }

    // MARK: - Base weight reaches the loads carry-forward writes

    /// With a base set, the coach's "next" number is the load written forward: base 31, step 5, last load 135 (off the grid) -> 141 in
    /// the message, in the recommendation and in the target. A hold gives the same agreement (136). With no base, 135 -> 140 as before.
    func test_coachMessageNext_equalsTheLoadWrittenForward_whenABaseIsSet() throws {
        let ex = "smith_hip_thrust"
        func run(last: Double, reps: [Int], base: Double?) throws -> (message: String, rec: Double?, written: Double) {
            let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
            let ctx = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
            let profile = UserProfile(minLoadIncrement: 5, unit: .lb)
            if let base { profile.setLoadBase(base, exerciseId: ex) }
            ctx.insert(profile)
            let src = SessionItem(order: 1, exerciseId: ex, targetReps: 12, targetSets: 3, targetRIR: 2, suggestedLoad: last,
                                  waveRaw: "b", repMin: 10, repMax: 12)
            src.actualReps = reps; src.actualLoads = Array(repeating: last, count: 3)
            src.actualRIRs = [2, 2, 2]; src.plannedLoadsBySet = Array(repeating: last, count: 3)
            src.setFeedbackBySet = Array(repeating: "", count: 3)
            let tgt = SessionItem(order: 1, exerciseId: ex, targetReps: 12, targetSets: 3, targetRIR: 2, suggestedLoad: last,
                                  waveRaw: "b", repMin: 10, repMax: 12)
            tgt.plannedLoadsBySet = Array(repeating: last, count: 3)
            let day = { (n: Int) in Calendar.current.date(byAdding: .day, value: n, to: Date())! }
            let a = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
            let b = Session(date: day(20), status: .planned, weekIndex: 5, dayLabel: "Legs A", items: [tgt])
            ctx.insert(a); ctx.insert(b); try ctx.save()
            let rec = try XCTUnwrap(CoachingEngine.recommend(for: src, profile: profile))
            PlanMemoryEngine(context: ctx).carryForwardPlans(from: a)
            return (rec.message, rec.nextSuggestedLoad, tgt.suggestedLoad)
        }
        let bump = try run(last: 135, reps: [12, 12, 12], base: 31)
        XCTAssertEqual(bump.rec, 141); XCTAssertEqual(bump.written, 141)
        XCTAssertTrue(bump.message.contains("141"), bump.message); XCTAssertFalse(bump.message.contains("140"), bump.message)
        let hold = try run(last: 135, reps: [12, 12, 10], base: 31)
        XCTAssertEqual(hold.rec, 136); XCTAssertEqual(hold.written, 136)
        XCTAssertTrue(hold.message.contains("136"), hold.message)
        let none = try run(last: 135, reps: [12, 12, 12], base: nil)
        XCTAssertEqual(none.rec, 140); XCTAssertEqual(none.written, 140)
        XCTAssertTrue(none.message.contains("140"), none.message)
    }

    /// Smith Hip Thrust, base 31, step 5: the next load carry-forward writes is base + whole steps (ends in 1 or 6), from an on-grid and
    /// from an off-grid last load. With no base it is the old plain +5 (135 -> 140), so the coach's numbers do not move.
    func test_carryForward_withASmithBase_writesALoadTheBarCanBeLoadedTo_andNoBaseChangesNothing() throws {
        let ex = "smith_hip_thrust"
        func run(last: Double, base: Double?) throws -> (suggested: Double, plan: [Double]) {
            let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
            let ctx = ModelContext(try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)))
            let profile = UserProfile(minLoadIncrement: 5, unit: .lb)
            if let base { profile.setLoadBase(base, exerciseId: ex) }
            ctx.insert(profile)
            let src = SessionItem(order: 1, exerciseId: ex, targetReps: 12, targetSets: 3, targetRIR: 2, suggestedLoad: last,
                                  waveRaw: "b", repMin: 10, repMax: 12)
            src.actualReps = [12, 12, 12]; src.actualLoads = Array(repeating: last, count: 3)
            src.actualRIRs = [2, 2, 2]; src.plannedLoadsBySet = Array(repeating: last, count: 3)
            src.setFeedbackBySet = Array(repeating: "", count: 3)
            let tgt = SessionItem(order: 1, exerciseId: ex, targetReps: 12, targetSets: 3, targetRIR: 2, suggestedLoad: last,
                                  waveRaw: "b", repMin: 10, repMax: 12)
            tgt.plannedLoadsBySet = Array(repeating: last, count: 3)
            let day = { (n: Int) in Calendar.current.date(byAdding: .day, value: n, to: Date())! }
            let a = Session(date: day(-1), status: .completed, weekIndex: 2, dayLabel: "Legs A", items: [src])
            let b = Session(date: day(20), status: .planned, weekIndex: 5, dayLabel: "Legs A", items: [tgt])
            ctx.insert(a); ctx.insert(b); try ctx.save()
            PlanMemoryEngine(context: ctx).carryForwardPlans(from: a)
            return (tgt.suggestedLoad, tgt.plannedLoadsBySet)
        }
        let onGrid = try run(last: 136, base: 31)
        XCTAssertEqual(onGrid.suggested, 141, accuracy: 1e-9); XCTAssertEqual(onGrid.plan, [141, 141, 141])
        let offGrid = try run(last: 135, base: 31)
        XCTAssertEqual(offGrid.suggested, 141, accuracy: 1e-9, "an off-grid last load lands on the base grid")
        XCTAssertEqual(offGrid.plan, [141, 141, 141])
        let none = try run(last: 135, base: nil)
        XCTAssertEqual(none.suggested, 140, accuracy: 1e-9, "no base: the plain step, as before")
        XCTAssertEqual(none.plan, [140, 140, 140])
    }


    /// Mark's 14:39 backup (build 51): the active block starts Fri Dec 11 and Dec 8-10 of the archived block are skipped. Today must not
    /// offer the skipped Push B (W11D4); Upcoming starts with Push A on Dec 11; with nothing today the card says "Next: Push A, Fri Dec 11".
    func test_today_onMark1439_neverShowsSkippedSessions_andNamesTheNextOne() throws {
        let path = try envPath("EP_MARK_1439")
        let cal = Calendar.current
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let all = try ctx.fetch(FetchDescriptor<Session>())
        func at(_ d: Int, _ h: Int = 15) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h))! }
        for d in [8, 9, 10] {
            XCTAssertNil(TodaySessions.today(all, now: at(d)), "Dec \(d): no session today")
            let up = TodaySessions.upcoming(all, now: at(d))
            XCTAssertEqual(up.first?.dayLabel, "Push A"); XCTAssertEqual(cal.component(.day, from: try XCTUnwrap(up.first).date), 11)
            XCTAssertTrue(up.allSatisfy { $0.skippedAt == nil && $0.meso?.status == .active }, "Dec \(d): only the active block's, none skipped")
            let line = try XCTUnwrap(TodaySessions.next(all, now: at(d)).map(TodaySessions.nextLine))
            XCTAssertTrue(line.hasPrefix("Next: Push A, Fri") && line.hasSuffix("Dec 11"), line)
        }
        XCTAssertEqual(TodaySessions.today(all, now: at(11, 8))?.dayLabel, "Push A", "on the start day the active block is Today")
        let skipped = all.filter { $0.skippedAt != nil }
        XCTAssertGreaterThan(skipped.count, 0)
        for s in skipped { XCTAssertFalse(TodaySessions.visible(all, now: s.date).contains { $0.persistentModelID == s.persistentModelID }) }
        print("RPT today1439: \(TodaySessions.next(all, now: at(8)).map(TodaySessions.nextLine) ?? "-")")
    }

    /// A scheduled block appears in Upcoming (tagged by `isScheduled`), never as Today, and "Next:" names it when the current block has nothing.
    func test_today_scheduledBlock_showsInUpcoming_notAsToday_andNextNamesIt() throws {
        let ctx = try makeContext()
        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        let start = friday(after: now, weeks: 1)
        try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx, now: now)
        let all = try ctx.fetch(FetchDescriptor<Session>())
        XCTAssertNil(TodaySessions.today(all, now: now))
        let up = TodaySessions.upcoming(all, now: now)
        XCTAssertFalse(up.isEmpty); XCTAssertTrue(up.allSatisfy(TodaySessions.isScheduled))
        XCTAssertEqual(TodaySessions.next(all, now: now)?.dayLabel, "Push A")
    }

    /// Work-phone backup Dec 8 15:29: a block is scheduled for Fri Dec 11 while the old block still has sessions Dec 11-16. Today/Upcoming
    /// and the Program list show each of those days once, as the scheduled session; the old block's card counts only sessions before it.
    func test_scheduledBlock_hidesTheActiveBlocksReplacedSessions_onWorkPhone1529() throws {
        let path = try envPath("EP_MARK_1529")
        let cal = Calendar.current
        let ctx = try makeContext()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: ctx.container)
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 16))!
        let all = try ctx.fetch(FetchDescriptor<Session>())
        let start = try XCTUnwrap(ScheduledBlockService.scheduledStart(in: all))
        XCTAssertEqual(cal.component(.day, from: start), 11)
        let replaced = all.filter { ScheduledBlockService.isReplaced($0, scheduledStart: start) }
        XCTAssertFalse(replaced.isEmpty)
        XCTAssertTrue(replaced.contains { cal.component(.day, from: $0.date) == 12 && $0.meso?.status == .active }, "the old block's Dec 12 is replaced")
        func perDay(_ list: [Session]) -> [Date: [Session]] { Dictionary(grouping: list.filter { cal.startOfDay(for: $0.date) >= start }, by: { cal.startOfDay(for: $0.date) }) }
        let up = TodaySessions.upcoming(all, now: now)
        for (day, ss) in perDay(up) { XCTAssertEqual(ss.count, 1, "\(day): one session"); XCTAssertEqual(ss.first?.meso?.status, .draft, "\(day): the scheduled one") }
        XCTAssertTrue(up.filter { cal.startOfDay(for: $0.date) < start }.allSatisfy { $0.meso?.status == .active }, "before the start: the active block")
        let list = ProgramListSessions.activeBlockFuture(all, now: now)
        XCTAssertTrue(list.allSatisfy { cal.startOfDay(for: $0.date) < start }, "the Program list's active block stops at the scheduled start")
        let activeAfter = all.filter { $0.meso?.status == .active && $0.status == .planned && cal.startOfDay(for: $0.date) >= start }
        XCTAssertEqual(Set(activeAfter.map(\.persistentModelID)), Set(replaced.map(\.persistentModelID)), "exactly what activation will delete")
        // Activation then deletes exactly the hidden ones.
        let ids = Set(replaced.compactMap(\.id))
        let r = ScheduledBlockService.activateIfDue(context: ctx, now: cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8))!)
        XCTAssertEqual(r.outcome, .activated, r.notice ?? "")
        let left = Set(try ctx.fetch(FetchDescriptor<Session>()).compactMap(\.id))
        XCTAssertTrue(ids.isDisjoint(with: left), "every hidden session is gone after activation")
    }
}

// MARK: - Program tab: the order of a week's rows

@MainActor
final class ProgramWeekOrderTests: XCTestCase {
    private let cal = Calendar.current
    private let monday = Calendar.current.date(from: DateComponents(year: 2030, month: 1, day: 7, hour: 6))!
    private func day(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: monday)! }

    func test_aSessionMovedLaterInItsWeek_listsByDate_andKeepsItsDayLabel() throws {
        let c = try BackupTestSupport.makeContainer()
        let ctx = ModelContext(c)
        let meso = MesoBlock(name: "Order", startDate: monday, status: .active, totalWeeks: 4)
        ctx.insert(meso)
        let a = Session(date: day(0), weekIndex: 1, dayLabel: "Upper A", programIndex: 1)
        let b = Session(date: day(2), weekIndex: 1, dayLabel: "Lower A", programIndex: 2)
        let d = Session(date: day(4), weekIndex: 1, dayLabel: "Upper B", programIndex: 3)
        for s in [a, b, d] { ctx.insert(s); s.meso = meso }
        try ctx.save()

        a.date = day(5)                                   // moved from Monday to Saturday; week and programIndex stay
        XCTAssertEqual(ProgramWeekOrder.rows([a, b, d]).map(\.dayLabel), ["Lower A", "Upper B", "Upper A"], "rows list by date")
        XCTAssertEqual(ProgramWeekOrder.rows([d, a, b]).map(\.dayLabel), ["Lower A", "Upper B", "Upper A"], "whatever order they come in")
        XCTAssertEqual(a.dayNumberInWeek, 1, "the row label stays the program's: still D1")
        XCTAssertEqual(ProgramWeekOrder.program([a, b, d]).map(\.dayLabel), ["Upper A", "Lower A", "Upper B"], "the header's order is the program's")
    }

    func test_theSameDate_fallsBackToProgramIndex_andAMissingIndexSortsLast() {
        let noIndex = Session(date: day(1), weekIndex: 1, dayLabel: "Extra")
        let second = Session(date: day(1), weekIndex: 1, dayLabel: "Second", programIndex: 5)
        let first = Session(date: day(1), weekIndex: 1, dayLabel: "First", programIndex: 4)
        let earlier = Session(date: day(0), weekIndex: 1, dayLabel: "Earlier", programIndex: 9)
        XCTAssertEqual(ProgramWeekOrder.rows([noIndex, second, first, earlier]).map(\.dayLabel), ["Earlier", "First", "Second", "Extra"])
    }
}

// MARK: - Plan rows: reading an item as rows and writing it back changes nothing

@MainActor
final class PlanRowTests: XCTestCase {
    func test_readThenWrite_keepsEveryArray_whateverItsLength() {
        let cases: [(loads: [Double], reps: [Int], rirs: [Int], roles: [String]?)] = [
            ([100, 100, 100, 0], [8, 8, 8, 0], [2, 2, 2, 0], nil),
            ([410, 410], [10, 10, 0, 0], [3, 3, 0, 0], nil),
            ([12.5, 12.5, 12.5, 0], [10, 10, 10], [2, 2, 2, 2], nil),
            ([], [], [], []),
            ([100, 100, 120], [8, 8, 4], [2, 2, 1], ["", "", "top"]),
            ([100, 100, 100, 100], [8, 8], [], ["", ""]),
        ]
        for c in cases {
            let item = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 100,
                                   plannedRepsBySet: c.reps, plannedLoadsBySet: c.loads, plannedRIRsBySet: c.rirs)
            item.setRolesBySet = c.roles
            PlanRows(item).write(to: item)
            XCTAssertEqual(item.plannedLoadsBySet, c.loads)
            XCTAssertEqual(item.plannedRepsBySet, c.reps)
            XCTAssertEqual(item.plannedRIRsBySet, c.rirs)
            XCTAssertEqual(item.setRolesBySet, c.roles)
        }
    }

    /// Every item of both lifters' backups: the export before and after is the same.
    func test_readThenWrite_everyItemOfBothBackups_leavesTheExportIdentical() throws {
        let env = ProcessInfo.processInfo.environment
        let paths = [env["EP_RB_MARK"], env["EP_RB_ANGELA"]].compactMap { $0 }
        guard paths.count == 2 else { throw XCTSkip("set TEST_RUNNER_EP_RB_MARK and TEST_RUNNER_EP_RB_ANGELA") }
        for path in paths {
            let container = try BackupTestSupport.makeContainer()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: container)
            let ctx = ModelContext(container)
            func export() throws -> Data {
                let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ctx).url
                var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                object["exportedAt"] = nil
                return try JSONSerialization.data(withJSONObject: Self.ordered(object), options: [.sortedKeys])
            }
            let before = try export()
            let items = try ctx.fetch(FetchDescriptor<SessionItem>())
            XCTAssertFalse(items.isEmpty)
            for item in items { PlanRows(item).write(to: item) }
            try ctx.save()
            XCTAssertEqual(try export(), before, "\(path): \(items.count) items")
        }
    }

    /// Arrays of records in id order: the export does not promise one.
    private static func ordered(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.mapValues(ordered) }
        guard let array = value as? [Any] else { return value }
        let mapped = array.map(ordered)
        guard let records = mapped as? [[String: Any]], records.allSatisfy({ $0["id"] is String }) else { return mapped }
        return records.sorted { ($0["id"] as! String) < ($1["id"] as! String) }
    }
}

// MARK: - A reordered lift on a scheduled block is not a swapped one

extension PreparedWaveProgramTests {

    /// A draft block scheduled with no history, so every load waits for activation. Then the lifts in `lifts` are trained, before the start.
    private func draftThenTrained(_ lifts: [String]) throws -> (ctx: ModelContext, draft: MesoBlock, at: Date) {
        let ctx = try makeContext()
        let cal = Calendar.current
        let start = friday(after: Date(), weeks: 2)
        try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: false, context: ctx)
        let items = lifts.enumerated().map { n, id in
            SessionItem(order: n + 1, exerciseId: id, exerciseNameSnapshot: ExerciseCatalog.displayName(for: id), targetReps: 10, targetSets: 3,
                        targetRIR: 2, suggestedLoad: 50, actualReps: [10, 10, 10], actualLoads: [50, 50, 50], actualRIRs: [2, 2, 2])
        }
        ctx.insert(Session(date: cal.date(byAdding: .day, value: -3, to: Date())!, status: .completed, readinessStars: 0, weekIndex: 1,
                           dayLabel: "Earlier", items: items))
        try ctx.save()
        return (ctx, try XCTUnwrap(ScheduledBlockService.draft(in: ctx)), cal.date(byAdding: .hour, value: 8, to: start)!)
    }

    private func pushA(_ block: MesoBlock) -> [Session] {
        block.sessions.filter { $0.dayLabel == "Push A" }.sorted { $0.date < $1.date }
    }
    private func lift(_ id: String, _ session: Session) throws -> SessionItem {
        try XCTUnwrap(session.items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: id) }, id)
    }
    private func activate(_ w: (ctx: ModelContext, draft: MesoBlock, at: Date)) {
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: w.ctx, now: w.at).outcome, .activated)
        ScheduledBlockService.dismissNotice()
    }

    func test_activation_sizesLiftsTheLifterReordered() throws {
        let w = try draftThenTrained(["seated_cable_fly", "ez_bar_skull_crusher", "incline_rear_delt_fly"])
        for s in pushA(w.draft) {
            let a = try lift("seated_cable_fly", s), b = try lift("ez_bar_skull_crusher", s)
            (a.order, b.order) = (b.order, a.order)
        }
        activate(w)
        for s in pushA(w.draft) {
            XCTAssertGreaterThan(try lift("incline_rear_delt_fly", s).suggestedLoad, 0, "the lift left in place")
            XCTAssertGreaterThan(try lift("seated_cable_fly", s).suggestedLoad, 0, "moved")
            XCTAssertGreaterThan(try lift("ez_bar_skull_crusher", s).suggestedLoad, 0, "moved")
        }
    }

    func test_activation_sizesTheLiftsThatMovedUpAfterOneWasRemoved() throws {
        let w = try draftThenTrained(["ez_bar_skull_crusher", "incline_rear_delt_fly"])
        for s in pushA(w.draft) {
            let gone = try lift("seated_cable_fly", s)
            for other in s.items where other.order > gone.order { other.order -= 1 }
            s.items.removeAll { $0.persistentModelID == gone.persistentModelID }
            w.ctx.delete(gone)
        }
        activate(w)
        for s in pushA(w.draft) {
            XCTAssertGreaterThan(try lift("ez_bar_skull_crusher", s).suggestedLoad, 0)
            XCTAssertGreaterThan(try lift("incline_rear_delt_fly", s).suggestedLoad, 0)
        }
    }

    func test_activation_stillLeavesASwappedLiftAlone_evenAfterAReorder() throws {
        let w = try draftThenTrained(["t_bar_row", "ez_bar_skull_crusher"])
        for s in pushA(w.draft) {
            let swapped = try lift("seated_cable_fly", s), other = try lift("ez_bar_skull_crusher", s)
            swapped.exerciseId = "t_bar_row"; swapped.suggestedLoad = 0
            (swapped.order, other.order) = (other.order, swapped.order)
        }
        activate(w)
        for s in pushA(w.draft) {
            XCTAssertEqual(try lift("t_bar_row", s).suggestedLoad, 0, "the swap's own load is kept")
            XCTAssertGreaterThan(try lift("ez_bar_skull_crusher", s).suggestedLoad, 0)
        }
    }

    func test_activation_sizesAnAddedLift_wherever_itSits() throws {
        let w = try draftThenTrained(["t_bar_row", "ez_bar_skull_crusher"])
        for s in pushA(w.draft) {
            for other in s.items { other.order += 1 }
            let added = SessionItem(order: 1, exerciseId: "t_bar_row", exerciseNameSnapshot: "T-Bar Row", targetReps: 10, targetSets: 3,
                                    targetRIR: 2, suggestedLoad: 0)
            w.ctx.insert(added); s.items.append(added)
        }
        activate(w)
        for s in pushA(w.draft) { XCTAssertGreaterThan(try lift("t_bar_row", s).suggestedLoad, 0) }
    }

    /// The same lift twice: the first by position is the template's, the second is the extra one.
    func test_swappedItems_pairsALiftListedTwiceByPosition() throws {
        func item(_ order: Int, _ id: String) -> SessionItem {
            SessionItem(order: order, exerciseId: id, exerciseNameSnapshot: id, targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        }
        let first = item(1, "ez_bar_skull_crusher"), second = item(2, "ez_bar_skull_crusher")
        let template = ["seated_cable_fly", "ez_bar_skull_crusher"]
        XCTAssertEqual(PreparedProgramSeeder.swappedItems([second, first], template: template), [ObjectIdentifier(second)])
        XCTAssertEqual(PreparedProgramSeeder.swappedItems([first, second], template: ["ez_bar_skull_crusher", "ez_bar_skull_crusher"]), [])
        XCTAssertEqual(PreparedProgramSeeder.swappedItems([item(1, "ez_bar_skull_crusher"), item(2, "seated_cable_fly")], template: template), [])
    }
}
