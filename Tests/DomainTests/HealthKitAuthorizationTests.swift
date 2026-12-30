import XCTest
import HealthKit
import SwiftData
@testable import ElitePerformance

// MARK: - Fakes

private final class FakeAuthorizer: HealthKitAuthorizing {
    var available = true
    var status: Result<HKAuthorizationRequestStatus, Error> = .success(.shouldRequest)
    var requestError: Error?
    private(set) var statusCalls = 0
    private(set) var requestCalls = 0

    var isHealthDataAvailable: Bool { available }
    func authorizationRequestStatus(read: Set<HKObjectType>) async throws -> HKAuthorizationRequestStatus {
        statusCalls += 1
        return try status.get()
    }
    func requestAuthorization(read: Set<HKObjectType>) async throws {
        requestCalls += 1
        if let requestError { throw requestError }
    }
}

private struct Boom: Error {}

/// A HealthKit with one strength workout and a heart-rate trace. `birth == nil` models a denied or
/// missing date of birth (the real call throws).
/// Every value stored from a workout, the recovery figure aside: what reading for a missing figure must leave alone.
private func storedBesidesTheFigure(_ s: Session) -> [String] {
    ["\(s.hkWorkoutUUID ?? "-") \(String(describing: s.hkWorkoutStart)) \(String(describing: s.hkWorkoutEnd)) \(s.hkDuration)",
     "\(s.hkActiveCalories) \(s.hkTotalCalories) \(s.hkAvgHeartRate) \(s.hkMaxHeartRate)",
     "\(s.hkZone1Seconds) \(s.hkZone2Seconds) \(s.hkZone3Seconds) \(s.hkZone4Seconds) \(s.hkZone5Seconds)",
     "\(s.hkHeartRateSeriesBPM) \(s.hkHeartRateSeriesStepSeconds) \(String(describing: s.hkGraphComplete))",
     "\(s.hkPostWorkoutHeartRateBPM) \(s.hkPostWorkoutHeartRateStepSeconds) \(String(describing: s.hkRecoveryComplete))",
     "\(String(describing: s.hkRecoverySampleCount)) \(String(describing: s.hkWorkoutSetByHand))"]
}

/// One read for a missing recovery figure: the workout, its readings, and those after it.
private let oneFigureRead = ["byID", "samples", "samples"]

/// Past the 48 hours after completion and the 7 minutes of the later reading.
private let pastTheFigureWindow: TimeInterval = 48 * 3600 + 7 * 60 + 1

private final class FakeSource: HealthKitDataSource {
    let workouts: [HKWorkout]
    let samples: [HKQuantitySample]
    let restingHR: Double?
    let birth: DateComponents?
    private(set) var calls: [String] = []

    init(workouts: [HKWorkout], samples: [HKQuantitySample], restingHR: Double? = 55, birth: DateComponents? = nil) {
        self.workouts = workouts; self.samples = samples; self.restingHR = restingHR; self.birth = birth
    }
    func workoutCandidates(from start: Date, to end: Date) async throws -> [HKWorkout] { calls.append("workouts"); return workouts }
    var basal: [BasalEnergy.Sample]?
    /// Reads Health was never asked about: each throws the error the real query gives for that.
    var notAsked: Set<String> = []
    /// Reads that fail as on a locked phone.
    var locked: Set<String> = []
    private func refuse(_ read: String) throws {
        if notAsked.contains(read) { throw HKError(.errorAuthorizationNotDetermined) }
        if locked.contains(read) { throw HKError(.errorDatabaseInaccessible) }
    }
    func basalSamples(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample] {
        calls.append("basal")
        try refuse("basal")
        return basal ?? [BasalEnergy.Sample(source: "watch", start: start, end: end, kilocalories: 120)]
    }
    func heartRateStats(from start: Date, to end: Date) async throws -> (avg: Double, max: Double) {
        calls.append("stats")
        duringStats?()
        try refuse("stats")
        if statsFail { throw Boom() }
        return (130, 150)
    }
    func workout(id: UUID) async throws -> HKWorkout? { calls.append("byID"); return workouts.first { $0.uuid == id } }
    var statsFail = false
    var samplesFail = false
    /// Runs while the sync is reading: what the lifter does in the meantime.
    var duringStats: (() -> Void)?
    /// Readings with named sources, in place of `samples`.
    var readings: [HeartReading]?
    func heartRateSamples(from start: Date, to end: Date) async throws -> [HeartReading] {
        calls.append("samples")
        try refuse("samples")
        if samplesFail { throw Boom() }
        let all = readings ?? samples.map {
            HeartReading(date: $0.startDate, bpm: $0.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())), source: "watch")
        }
        return all.filter { $0.date >= start && $0.date <= end }
    }
    /// The real statistics query does not answer "nothing" with an empty result: it fails with "no data".
    func restingHeartRateAverage(endingAt end: Date, lookbackDays: Int) async throws -> Double? {
        calls.append("rhr")
        try refuse("rhr")
        guard let restingHR else { throw HKError(.errorNoData) }
        return restingHR
    }
    func dateOfBirthComponents() throws -> DateComponents {
        calls.append("dob")
        // As the real call does with no date of birth, or with access to it denied: an error with no HealthKit code.
        guard let birth else { throw NSError(domain: "Foundation._GenericObjCError", code: 0) }
        return birth
    }
}

// MARK: - Coordinator

@MainActor
final class HealthKitAuthorizationCoordinatorTests: XCTestCase {

    private func make(_ authorizer: FakeAuthorizer) -> HealthKitAuthorizationCoordinator {
        HealthKitAuthorizationCoordinator(authorizer: authorizer)
    }

    func test_requestsOnlyWhenStatusIsShouldRequest() async {
        let granted = FakeAuthorizer(); granted.status = .success(.unnecessary)
        let outcome = await make(granted).attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(outcome, .notNeeded)
        XCTAssertEqual(granted.statusCalls, 1)
        XCTAssertEqual(granted.requestCalls, 0, "everything already decided: no request")

        let fresh = FakeAuthorizer()
        let requested = await make(fresh).attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(requested, .requested)
        XCTAssertEqual(fresh.requestCalls, 1)
    }

    func test_requestsOncePerLaunch() async {
        let auth = FakeAuthorizer()
        let coordinator = make(auth)
        _ = await coordinator.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        let second = await coordinator.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(second, .alreadyRequestedThisLaunch)
        XCTAssertEqual(auth.requestCalls, 1)
        XCTAssertEqual(auth.statusCalls, 1, "a later active moment doesn't even re-check")
    }

    func test_neverWhileOnboardingIsIncomplete_thenRequestsOnceItIs() async {
        let auth = FakeAuthorizer()
        let coordinator = make(auth)
        let early = await coordinator.attemptIfNeeded(onboardingComplete: false, isNothingPresented: { true })
        XCTAssertEqual(early, .deferredOnboarding)
        XCTAssertEqual(auth.statusCalls, 0)
        XCTAssertEqual(auth.requestCalls, 0)
        XCTAssertFalse(coordinator.requestedThisLaunch, "a deferral doesn't use up the launch's request")

        let later = await coordinator.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(later, .requested)
        XCTAssertEqual(auth.requestCalls, 1)
    }

    func test_defersWhileSomethingIsPresented_andRetriesAtTheNextActiveMoment() async {
        let auth = FakeAuthorizer()
        let coordinator = make(auth)
        let blocked = await coordinator.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { false })
        XCTAssertEqual(blocked, .deferredPresentation)
        XCTAssertEqual(auth.requestCalls, 0)
        XCTAssertFalse(coordinator.requestedThisLaunch)

        let clear = await coordinator.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(clear, .requested)
        XCTAssertEqual(auth.requestCalls, 1)
    }

    func test_errorsAreLoggedNotThrown() async {
        let statusFails = FakeAuthorizer(); statusFails.status = .failure(Boom())
        let c1 = make(statusFails)
        let o1 = await c1.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        guard case .statusFailed = o1 else { return XCTFail("\(o1)") }
        XCTAssertEqual(statusFails.requestCalls, 0)
        XCTAssertFalse(c1.requestedThisLaunch, "a failed status check can be retried")

        let requestFails = FakeAuthorizer(); requestFails.requestError = Boom()
        let c2 = make(requestFails)
        let o2 = await c2.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        guard case .requestFailed = o2 else { return XCTFail("\(o2)") }
        let again = await c2.attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(again, .alreadyRequestedThisLaunch, "still only one request per launch")
        XCTAssertEqual(requestFails.requestCalls, 1)
    }

    func test_unavailableHealthData_doesNothing() async {
        let auth = FakeAuthorizer(); auth.available = false
        let outcome = await make(auth).attemptIfNeeded(onboardingComplete: true, isNothingPresented: { true })
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(auth.statusCalls, 0)
        XCTAssertEqual(auth.requestCalls, 0)
    }

    func test_readSet_includesWorkoutsHeartRateAndDateOfBirth() {
        let full = HealthKitReadSet.full
        XCTAssertTrue(full.contains(HKObjectType.workoutType()))
        XCTAssertTrue(full.contains(HKObjectType.quantityType(forIdentifier: .heartRate)!))
        XCTAssertTrue(full.contains(HKObjectType.quantityType(forIdentifier: .restingHeartRate)!))
        XCTAssertTrue(full.contains(HKObjectType.characteristicType(forIdentifier: .dateOfBirth)!))
    }
}

// MARK: - Sync never waits on authorization

@MainActor
final class HealthKitSyncWithoutAuthorizationTests: XCTestCase {

    private var container: ModelContainer!

    private let completedAt = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
                             UserProfile.self, User.self, CustomExercise.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        return ModelContext(container)
    }

    private func completedSession(_ ctx: ModelContext) -> Session {
        let s = Session(date: completedAt, status: .completed, weekIndex: 1, dayLabel: "Push B", items: [])
        s.completedAt = completedAt
        ctx.insert(s)
        return s
    }

    /// A 45-minute strength workout ending shortly before completion, with an 8-point HR trace at 140 bpm.
    private func source(birth: DateComponents? = nil, noWorkout: Bool = false) -> FakeSource {
        let start = completedAt.addingTimeInterval(-50 * 60), end = completedAt.addingTimeInterval(-5 * 60)
        let workout = HKWorkout(activityType: .traditionalStrengthTraining, start: start, end: end)
        let unit = HKUnit.count().unitDivided(by: .minute())
        let type = HKQuantityType(.heartRate)
        let samples = (0..<8).map { i -> HKQuantitySample in
            let t = start.addingTimeInterval(Double(i) * 6 * 60)
            return HKQuantitySample(type: type, quantity: HKQuantity(unit: unit, doubleValue: 140), start: t, end: t)
        }
        return FakeSource(workouts: noWorkout ? [] : [workout], samples: samples, restingHR: 55, birth: birth)
    }

    private func zones(_ s: Session) -> [Double] {
        [s.hkZone1Seconds, s.hkZone2Seconds, s.hkZone3Seconds, s.hkZone4Seconds, s.hkZone5Seconds].map { Double($0) }
    }

    func test_syncRunsWithNoAuthorizationAtAll_andLinksTheWorkout() async throws {
        let ctx = try makeContext()
        let session = completedSession(ctx)
        let src = source()
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: src)

        XCTAssertNotNil(session.hkWorkoutUUID, "linked using existing grants")
        XCTAssertTrue(src.calls.contains("workouts"))
        XCTAssertGreaterThan(zones(session).reduce(0, +), 0)
    }

    func test_dateOfBirthDenied_stillLinks_andUsesPercentOfMaxZones() async throws {
        let ctx = try makeContext()
        let denied = completedSession(ctx)
        let src = source(birth: nil)                 // dateOfBirthComponents() throws
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(denied, in: ctx, source: src)
        XCTAssertNotNil(denied.hkWorkoutUUID, "a missing date of birth must not stop the link")
        XCTAssertTrue(src.calls.contains("dob"))

        // Same trace with an age: the HRR model gives a different distribution than %-of-observed-max.
        let ctx2 = try makeContext()
        let aged = completedSession(ctx2)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(
            aged, in: ctx2, source: source(birth: DateComponents(year: 1990, month: 1, day: 1)))
        XCTAssertNotNil(aged.hkWorkoutUUID)
        XCTAssertNotEqual(zones(denied), zones(aged), "no age -> %-of-max zones; with an age -> HRR zones")
    }

    func test_settingsBirthdate_isUsedWhenHealthHasNone() async throws {
        let ctx = try makeContext()
        let profile = UserProfile()
        profile.birthDateOverride = Calendar.current.date(from: DateComponents(year: 1990, month: 1, day: 1))
        ctx.insert(profile)
        let viaSettings = completedSession(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(viaSettings, in: ctx, source: source(birth: nil))

        let ctx2 = try makeContext()
        let viaHealth = completedSession(ctx2)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(
            viaHealth, in: ctx2, source: source(birth: DateComponents(year: 1990, month: 1, day: 1)))

        XCTAssertNotNil(viaSettings.hkWorkoutUUID)
        XCTAssertEqual(zones(viaSettings), zones(viaHealth), "same birth year -> same HRR zones")
    }

    func test_noWorkout_returnsWithoutLinking_andWithoutThrowing() async throws {
        let ctx = try makeContext()
        let session = completedSession(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: source(noWorkout: true))
        XCTAssertNil(session.hkWorkoutUUID)
    }

    /// Structure: the only production call to `requestAuthorization(` is the coordinator's.
    func test_onlyTheCoordinatorRequestsAuthorization() throws {
        var dir = URL(fileURLWithPath: "\(#filePath)").deletingLastPathComponent()
        let fm = FileManager.default
        while dir.path != "/", !["App", "Domain", "Features"].allSatisfy({ fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
            dir.deleteLastPathComponent()
        }
        guard dir.path != "/" else { return XCTFail("source root not found") }
        var offenders: [String] = []
        var scanned = 0
        for folder in ["App", "Domain", "Features"] {
            let walker = try XCTUnwrap(fm.enumerator(at: dir.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in walker where url.pathExtension == "swift" {
                scanned += 1
                let text = UniversalityGuardTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
                if text.contains("requestAuthorization(") && url.lastPathComponent != "HealthKitAuthorizationCoordinator.swift" {
                    offenders.append(url.lastPathComponent)
                }
            }
        }
        XCTAssertGreaterThan(scanned, 50)
        XCTAssertEqual(offenders, [], "HealthKit authorization may only be requested by HealthKitAuthorizationCoordinator")
    }
}

// MARK: - Resting energy

@MainActor
final class BasalEnergyTests: XCTestCase {

    private let midnight = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ hours: Double) -> Date { midnight.addingTimeInterval(hours * 3600) }
    private func sample(_ source: String, _ from: Double, _ to: Double, _ kcal: Double) -> BasalEnergy.Sample {
        BasalEnergy.Sample(source: source, start: at(from), end: at(to), kilocalories: kcal)
    }
    private func total(_ samples: [BasalEnergy.Sample]) -> Double {
        BasalEnergy.kilocalories(samples, from: at(14), to: at(14.5))
    }

    /// Midnight to mid-afternoon at 75 an hour: a half-hour workout gets half an hour of it, not fifteen hours.
    func test_aSampleReachingBackToMidnight_countsOnlyTheWorkoutsShare() {
        XCTAssertEqual(total([sample("app", 0, 15, 1125)]), 37.5, accuracy: 0.001)
    }

    func test_insideCountsWhole_outsideNotAtAll_andAnEdgeInPart() {
        XCTAssertEqual(total([sample("watch", 14.1, 14.2, 8)]), 8, accuracy: 0.001)
        XCTAssertEqual(total([sample("watch", 12, 13, 80), sample("watch", 15, 16, 80)]), 0, accuracy: 0.001)
        XCTAssertEqual(total([sample("watch", 13.5, 14.25, 60)]), 20, accuracy: 0.001)
        XCTAssertEqual(total([sample("watch", 14, 14.25, 20), sample("watch", 14.25, 14.5, 20)]), 40, accuracy: 0.001)
        XCTAssertEqual(total([sample("watch", 14.2, 14.2, 3)]), 3, accuracy: 0.001)
    }

    func test_twoSourcesOverTheSameMinutes_areNotAddedTogether() {
        XCTAssertEqual(total([sample("watch", 14, 14.5, 40), sample("app", 0, 15, 1125)]), 40, accuracy: 0.001)
        // One covers the first half only: the other fills the rest.
        XCTAssertEqual(total([sample("watch", 14, 14.25, 30), sample("app", 0, 15, 1125)]), 30 + 18.75, accuracy: 0.001)
    }

    func test_theSyncStoresTheWorkoutsShare() async throws {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let ctx = ModelContext(container)
        let session = Session(date: at(14.6), status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        session.completedAt = at(14.6)
        ctx.insert(session)
        let source = FakeSource(workouts: [HKWorkout(activityType: .traditionalStrengthTraining, start: at(14), end: at(14.5))], samples: [])
        source.basal = [sample("app", 0, 15, 1125)]
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: source)
        XCTAssertEqual(session.hkTotalCalories, 37.5, accuracy: 0.001)
    }
}

// MARK: - Which workout is attached

@MainActor
final class WorkoutMatchTests: XCTestCase {

    private let noon = Date(timeIntervalSince1970: 1_790_000_000)
    private func at(_ minutes: Double) -> Date { noon.addingTimeInterval(minutes * 60) }
    private func workout(_ from: Double, _ to: Double, _ strength: Int = 0) -> WorkoutMatch.Candidate {
        WorkoutMatch.Candidate(start: at(from), end: at(to), strength: strength)
    }
    /// A session from minute 0 to minute 45.
    private func lifted(_ c: [WorkoutMatch.Candidate]) -> Int? { WorkoutMatch.best(c, startedAt: at(0), completedAt: at(45)) }
    private func unstamped(_ c: [WorkoutMatch.Candidate]) -> Int? { WorkoutMatch.best(c, startedAt: nil, completedAt: at(45)) }

    func test_aWorkoutOutsideTheSession_isNotAttached() {
        XCTAssertNil(lifted([workout(-30, -5, 2)]), "ended before the first set")
        XCTAssertNil(lifted([workout(50, 70, 2)]), "started after completion")
        XCTAssertEqual(lifted([workout(-30, 1)]), 0, "any overlap counts")
        XCTAssertNil(lifted([]))
    }

    func test_longestOverlapWins_thenStrengthTraining() {
        XCTAssertEqual(lifted([workout(-30, 10, 2), workout(5, 45, 0)]), 1)
        XCTAssertEqual(lifted([workout(-5, 50, 0), workout(-2, 47, 2), workout(-1, 46, 1)]), 1, "all cover the session: strength")
    }

    func test_withNoStart_itMustContainCompletion_orEndWithinFifteenMinutes() {
        XCTAssertEqual(unstamped([workout(-60, 90)]), 0)
        XCTAssertEqual(unstamped([workout(0, 30)]), 0, "ended 15 minutes before")
        XCTAssertEqual(unstamped([workout(50, 60)]), 0, "ended 15 minutes after")
        XCTAssertNil(unstamped([workout(0, 29)]))
        XCTAssertNil(unstamped([workout(55, 70)]))
        XCTAssertEqual(unstamped([workout(10, 40, 2), workout(10, 55, 0)]), 1, "more of the half hour around completion")
    }

    func test_withNoCompletion_nothingMatches() {
        XCTAssertNil(WorkoutMatch.best([workout(0, 45, 2)], startedAt: at(0), completedAt: nil))
    }

    func test_theSyncAttachesNothingFromBeforeTheFirstSet() async throws {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let ctx = ModelContext(container)
        let session = Session(date: at(45), status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        session.startedAt = at(0); session.completedAt = at(45)
        ctx.insert(session)
        let walk = HKWorkout(activityType: .walking, start: at(-30), end: at(-5))
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: FakeSource(workouts: [walk], samples: []))
        XCTAssertNil(session.hkWorkoutUUID)
    }
}

// MARK: - A link is kept

@MainActor
final class HealthKitLinkKeptTests: XCTestCase {

    private var container: ModelContainer!
    private let end = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        return ModelContext(container)
    }

    private func workout(_ minutes: Double = 45) -> HKWorkout {
        HKWorkout(activityType: .traditionalStrengthTraining, start: end.addingTimeInterval(-minutes * 60), end: end)
    }

    private func beats(_ offsets: [Double], bpm: Double) -> [HKQuantitySample] {
        offsets.map {
            HKQuantitySample(type: HKQuantityType(.heartRate),
                             quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: bpm),
                             start: end.addingTimeInterval($0), end: end.addingTimeInterval($0))
        }
    }

    private func linked(_ ctx: ModelContext, to id: UUID) -> Session {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.completedAt = end
        s.hkWorkoutUUID = id.uuidString
        s.hkDuration = 100; s.hkActiveCalories = 11; s.hkTotalCalories = 22
        s.hkHeartRateSeriesBPM = [99]; s.hkZone2Seconds = 33
        ctx.insert(s)
        return s
    }

    private func everythingButRecovery(_ s: Session) -> [String] {
        ["\(s.hkWorkoutUUID ?? "-")", "\(s.hkDuration)", "\(s.hkActiveCalories)", "\(s.hkTotalCalories)", "\(s.hkHeartRateSeriesBPM)", "\(s.hkZone2Seconds)"]
    }

    func test_recoveryIsFilledForSessionsCompletedInTheLastTwoDays_only() async throws {
        let ctx = try makeContext()
        let mine = workout()
        let recent = linked(ctx, to: mine.uuid), old = linked(ctx, to: mine.uuid)
        old.completedAt = end.addingTimeInterval(-2 * 3600)
        let now = end.addingTimeInterval(47 * 3600)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: now, source: FakeSource(workouts: [mine], samples: beats([10, 60], bpm: 118)))
        XCTAssertEqual(recent.hkPostWorkoutHeartRateBPM.first, 118, "completed 47 hours ago")
        XCTAssertEqual(old.hkPostWorkoutHeartRateBPM, [], "completed 49 hours ago")
    }

    /// Structure: app open (both ways) and History ask for it.
    func test_appOpenAndHistoryRefreshRecovery() throws {
        XCTAssertEqual(try HealthKitSource.text("App/ContentView.swift").components(separatedBy: "lookAtHealthAgain()").count - 1, 3,
                       "defined once, called on appear and on becoming active")
        XCTAssertTrue(try HealthKitSource.text("App/ContentView.swift").contains("refreshRecentLinked(in: modelContext)"))
        XCTAssertTrue(try HealthKitSource.text("Features/History/HistoryView.swift").contains("refreshRecentLinked(in: modelContext)"))
    }

    private func unlinked(_ ctx: ModelContext, completed: Date) -> Session {
        let s = Session(date: completed, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.startedAt = completed.addingTimeInterval(-45 * 60); s.completedAt = completed
        ctx.insert(s)
        return s
    }

    func test_anUnlinkedSessionFromTheLastTwoDays_isSearchedAgain_byTheSameRule() async throws {
        let ctx = try makeContext()
        let found = unlinked(ctx, completed: end)
        let old = unlinked(ctx, completed: end.addingTimeInterval(-3 * 3600))
        let now = end.addingTimeInterval(46 * 3600)
        let source = FakeSource(workouts: [workout()], samples: beats([10, 60], bpm: 118))
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx, now: now, source: source)
        XCTAssertNotNil(found.hkWorkoutUUID, "completed 46 hours ago")
        XCTAssertNil(old.hkWorkoutUUID, "completed 49 hours ago")

        let ctx2 = try makeContext()
        let apart = unlinked(ctx2, completed: end.addingTimeInterval(3 * 3600))
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx2, now: end.addingTimeInterval(4 * 3600),
                                                                     source: FakeSource(workouts: [workout()], samples: []))
        XCTAssertNil(apart.hkWorkoutUUID, "the workout ended before the session began")
        XCTAssertTrue(try HealthKitSource.text("App/ContentView.swift").contains("retryRecentUnlinked(in: modelContext)"))
    }

    /// A linked session with nothing but the link: what a first sync before the heart rate arrived leaves.
    private func bare(_ ctx: ModelContext, to id: UUID) -> Session {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.completedAt = end
        s.hkWorkoutUUID = id.uuidString
        ctx.insert(s)
        return s
    }

    private func zoneTotal(_ s: Session) -> Double { s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds }

    /// Heart rate through the 45-minute workout.
    private var during: [HKQuantitySample] { beats([-2400, -1800, -1200, -600, -60], bpm: 140) }

    func test_anEmptyGraphAndZones_areFilledFromTheLinkedWorkout() async throws {
        let ctx = try makeContext()
        let mine = workout(), other = workout()
        let session = bare(ctx, to: mine.uuid)
        let source = FakeSource(workouts: [other, mine], samples: during)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: end.addingTimeInterval(3600), source: source)
        XCTAssertEqual(session.hkWorkoutUUID, mine.uuid.uuidString, "the link is the same")
        XCTAssertEqual(session.hkHeartRateSeriesBPM.first, 140)
        XCTAssertGreaterThan(session.hkHeartRateSeriesStepSeconds, 0)
        XCTAssertGreaterThan(zoneTotal(session), 0)
        XCTAssertEqual(session.hkTotalCalories, 120, accuracy: 0.001, "was zero")
        XCTAssertFalse(source.calls.contains("workouts"), "no search for another workout")
    }

    func test_anIncompleteSeries_andTheValuesReadWithIt_areReadAgain() async throws {
        let ctx = try makeContext()
        let mine = workout()
        let graphOnly = bare(ctx, to: mine.uuid)
        graphOnly.hkHeartRateSeriesBPM = [99]; graphOnly.hkHeartRateSeriesStepSeconds = 7; graphOnly.hkTotalCalories = 22
        graphOnly.hkAvgHeartRate = 90; graphOnly.hkMaxHeartRate = 91
        let zonesOnly = bare(ctx, to: mine.uuid)
        zonesOnly.hkZone2Seconds = 33
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: end.addingTimeInterval(3600),
                                                                     source: FakeSource(workouts: [mine], samples: during))
        XCTAssertEqual(graphOnly.hkHeartRateSeriesBPM.first, 140)
        XCTAssertEqual(graphOnly.hkHeartRateSeriesStepSeconds, 20)
        XCTAssertEqual([graphOnly.hkTotalCalories, graphOnly.hkAvgHeartRate, graphOnly.hkMaxHeartRate], [120, 130, 150])
        XCTAssertGreaterThan(zoneTotal(graphOnly), 0)
        XCTAssertEqual(zonesOnly.hkHeartRateSeriesBPM.first, 140)
        XCTAssertGreaterThan(zoneTotal(zonesOnly), 33, "zones without a graph are read again with it")
    }

    func test_aCompleteSeries_andEveryValueStoredWithIt_areNeverChanged_alsoByASecondComplete() async throws {
        let ctx = try makeContext()
        // Recent by the real clock, which a second Complete uses.
        let done = Date().addingTimeInterval(-3600)
        let mine = HKWorkout(activityType: .traditionalStrengthTraining, start: done.addingTimeInterval(-2700), end: done)
        let s = Session(date: done, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.completedAt = done
        ctx.insert(s)
        s.hkWorkoutUUID = mine.uuid.uuidString; s.hkWorkoutStart = mine.startDate; s.hkWorkoutEnd = done; s.hkDuration = 100
        s.hkActiveCalories = 11; s.hkTotalCalories = 22; s.hkAvgHeartRate = 90; s.hkMaxHeartRate = 91
        s.hkZone1Seconds = 1; s.hkZone2Seconds = 2; s.hkZone3Seconds = 3; s.hkZone4Seconds = 4; s.hkZone5Seconds = 5
        s.hkHeartRateSeriesBPM = [99, 98]; s.hkHeartRateSeriesStepSeconds = 7
        s.hkPostWorkoutHeartRateBPM = [97, 96]; s.hkPostWorkoutHeartRateStepSeconds = 5
        s.hkGraphComplete = true; s.hkRecoveryComplete = true
        func everything() -> [String] {
            ["\(s.hkWorkoutUUID ?? "-")", "\(s.hkDuration)", "\(s.hkActiveCalories)", "\(s.hkTotalCalories)", "\(s.hkAvgHeartRate)",
             "\(s.hkMaxHeartRate)", "\(s.hkZone1Seconds) \(s.hkZone2Seconds) \(s.hkZone3Seconds) \(s.hkZone4Seconds) \(s.hkZone5Seconds)",
             "\(s.hkHeartRateSeriesBPM) \(s.hkHeartRateSeriesStepSeconds)",
             "\(s.hkPostWorkoutHeartRateBPM) \(s.hkPostWorkoutHeartRateStepSeconds)", "\(String(describing: s.hkGraphComplete))",
             "\(String(describing: s.hkRecoveryComplete))"]
        }
        let before = everything()
        let readings = [-2000.0, -10, 1, 60, 119].map { offset -> HKQuantitySample in
            HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 140),
                             start: done.addingTimeInterval(offset), end: done.addingTimeInterval(offset))
        }
        let source = FakeSource(workouts: [mine], samples: readings)
        let late = done.addingTimeInterval(pastTheFigureWindow)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: late, source: source)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, now: late, source: source)
        XCTAssertEqual(source.calls, [], "past the window Health is not asked")

        // No figure yet: each of the two asks once more for it, and for nothing else.
        let others = storedBesidesTheFigure(s)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: source)
        XCTAssertEqual(source.calls, oneFigureRead)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source)   // a second Complete
        XCTAssertEqual(source.calls, oneFigureRead + oneFigureRead)
        XCTAssertEqual(everything(), before)
        XCTAssertEqual(storedBesidesTheFigure(s), others)
        XCTAssertNil(s.hkRecoveryStartBPM)

        // The later reading arrives: once the figure is stored, Health is not asked.
        let arrived = FakeSource(workouts: [mine], samples: readings + [
            HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 101),
                             start: done.addingTimeInterval(125), end: done.addingTimeInterval(125))])
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: arrived)
        XCTAssertEqual(s.hkRecoveryLaterBPM, 101)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: arrived)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: arrived)
        XCTAssertEqual(arrived.calls, oneFigureRead)
        XCTAssertEqual(everything(), before)
        XCTAssertEqual(storedBesidesTheFigure(s), others)
    }

    func test_aSessionCompletedMoreThanTwoDaysAgo_getsNoGraphZonesOrCalories() async throws {
        let ctx = try makeContext()
        let mine = workout()
        let session = bare(ctx, to: mine.uuid)
        let now = end.addingTimeInterval(49 * 3600)
        let source = FakeSource(workouts: [mine], samples: during)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: now, source: source)
        await HealthKitWorkoutSummarySyncService.refreshLinked(session, in: ctx, now: now, source: source)   // a second Complete
        XCTAssertEqual(session.hkHeartRateSeriesBPM, [])
        XCTAssertEqual(zoneTotal(session), 0)
        XCTAssertEqual(session.hkTotalCalories, 0)
    }

    /// The path of a second Complete and of the launch auto-finish: both call this.
    func test_syncingALinkedSession_keepsTheLink_andFillsOnlyRecovery() async throws {
        let ctx = try makeContext()
        let mine = workout(20), better = workout(45)
        let session = linked(ctx, to: mine.uuid)
        let before = everythingButRecovery(session)
        let source = FakeSource(workouts: [better, mine], samples: beats([10, 60, 110], bpm: 120))
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: source)
        XCTAssertEqual(everythingButRecovery(session), before)
        XCTAssertEqual(session.hkPostWorkoutHeartRateBPM.first, 120)
        XCTAssertGreaterThan(session.hkPostWorkoutHeartRateStepSeconds, 0)
        XCTAssertFalse(source.calls.contains("workouts"), "no search for another workout")
        XCTAssertFalse(source.calls.contains("basal"))
    }

    func test_recoveryAlreadyThere_isNotRewritten() async throws {
        let ctx = try makeContext()
        let mine = workout()
        let session = linked(ctx, to: mine.uuid)
        session.hkPostWorkoutHeartRateBPM = [101, 90]; session.hkPostWorkoutHeartRateStepSeconds = 5
        await HealthKitWorkoutSummarySyncService.refreshLinked(session, in: ctx, source: FakeSource(workouts: [mine], samples: beats([10, 60], bpm: 150)))
        XCTAssertEqual(session.hkPostWorkoutHeartRateBPM, [101, 90])
        XCTAssertEqual(session.hkPostWorkoutHeartRateStepSeconds, 5)
    }

    func test_recoveryIsNotReadBeforeTheTwoMinutesAreOver_norWithoutTheWorkout() async throws {
        let ctx = try makeContext()
        let mine = workout()
        let session = linked(ctx, to: mine.uuid)
        await HealthKitWorkoutSummarySyncService.refreshLinked(session, in: ctx, now: end.addingTimeInterval(60),
                                                                 source: FakeSource(workouts: [mine], samples: beats([10, 50], bpm: 150)))
        XCTAssertEqual(session.hkPostWorkoutHeartRateBPM, [])
        await HealthKitWorkoutSummarySyncService.refreshLinked(session, in: ctx, source: FakeSource(workouts: [], samples: beats([10, 50], bpm: 150)))
        XCTAssertEqual(session.hkPostWorkoutHeartRateBPM, [])
    }

    func test_aReadThatFails_leavesNoHalfLink() async throws {
        let ctx = try makeContext()
        let session = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        session.completedAt = end
        ctx.insert(session)
        let source = FakeSource(workouts: [workout()], samples: [])
        source.statsFail = true
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(session, in: ctx, source: source)
        XCTAssertNil(session.hkWorkoutUUID)
        XCTAssertEqual(session.hkTotalCalories, 0)
    }
}

/// A source file of the app, with comments removed.
private enum HealthKitSource {
    static func text(_ path: String) throws -> String {
        var dir = URL(fileURLWithPath: "\(#filePath)").deletingLastPathComponent()
        while dir.path != "/", !FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path) { dir.deleteLastPathComponent() }
        return UniversalityGuardTests.strippingComments(try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8))
    }
}

// MARK: - Heart-rate series hold measured readings only

@MainActor
final class HealthKitMeasuredSeriesTests: XCTestCase {

    private var container: ModelContainer!
    private let end = Date(timeIntervalSince1970: 1_790_000_000)
    private var mine: HKWorkout!

    override func setUp() async throws {
        mine = HKWorkout(activityType: .traditionalStrengthTraining, start: end.addingTimeInterval(-45 * 60), end: end)
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self, UserProfile.self, User.self, CustomExercise.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        return ModelContext(container)
    }

    private func beat(_ offset: Double, _ bpm: Double) -> HKQuantitySample {
        HKQuantitySample(type: HKQuantityType(.heartRate), quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: bpm),
                         start: end.addingTimeInterval(offset), end: end.addingTimeInterval(offset))
    }

    /// The workout's readings: stopping a minute short of the end, or reaching it.
    private var cutOff: [HKQuantitySample] { stride(from: -2400.0, through: -60, by: 5).map { beat($0, 140) } }
    private var toTheEnd: [HKQuantitySample] { cutOff + [beat(-10, 120)] }
    /// Five readings in the first 14 seconds after the workout; then the rest of the two minutes.
    private var fiveReadings: [HKQuantitySample] { [(1.0, 150.0), (4, 148), (7, 146), (10, 144), (13, 142)].map { beat($0.0, $0.1) } }
    private var allTwoMinutes: [HKQuantitySample] { fiveReadings + [(30.0, 130.0), (60, 120), (90, 110), (116, 100)].map { beat($0.0, $0.1) } }

    private func source(_ samples: [HKQuantitySample]) -> FakeSource { FakeSource(workouts: [mine], samples: samples) }

    private func session(_ ctx: ModelContext, completedAfter: Double) -> Session {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.startedAt = end.addingTimeInterval(-45 * 60); s.completedAt = end.addingTimeInterval(completedAfter)
        ctx.insert(s)
        return s
    }

    /// What the last build stored 14 seconds after a workout: five readings, then the last one repeated.
    private func storedBefore(_ ctx: ModelContext) -> Session {
        let s = session(ctx, completedAfter: 14)
        s.hkWorkoutUUID = mine.uuid.uuidString; s.hkWorkoutStart = mine.startDate; s.hkWorkoutEnd = mine.endDate
        s.hkPostWorkoutHeartRateBPM = [150, 148, 144] + Array(repeating: 142, count: 21); s.hkPostWorkoutHeartRateStepSeconds = 5
        s.hkHeartRateSeriesBPM = [99]; s.hkHeartRateSeriesStepSeconds = 7
        s.hkAvgHeartRate = 90; s.hkMaxHeartRate = 91; s.hkTotalCalories = 22; s.hkZone2Seconds = 33
        return s
    }

    private func stored(_ s: Session) -> [String] {
        ["\(s.hkPostWorkoutHeartRateBPM)", "\(s.hkHeartRateSeriesBPM)", "\(s.hkAvgHeartRate)", "\(s.hkMaxHeartRate)", "\(s.hkTotalCalories)", "\(s.hkZone2Seconds)"]
    }

    private func refresh(_ ctx: ModelContext, at seconds: Double, _ source: FakeSource) async {
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: end.addingTimeInterval(seconds), source: source)
    }

    func test_completing14SecondsAfterTheWorkout_storesTheReadingsThereAre_andReadsAgainUntilTheyReachTheEnd() async throws {
        let ctx = try makeContext()
        let s = session(ctx, completedAfter: 14)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(toTheEnd + fiveReadings))
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.count, 3, "0, 5 and 10 seconds: the last reading is at 13")
        XCTAssertEqual(s.hkRecoveryComplete, false)

        await refresh(ctx, at: 600, source(toTheEnd + allTwoMinutes))
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.count, 24)
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.last, 100)
        XCTAssertEqual(s.hkRecoveryComplete, true)

        let later = source(toTheEnd + [beat(5, 77), beat(116, 66)])
        let others = storedBesidesTheFigure(s)
        await refresh(ctx, at: 7200, later)
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.last, 100, "a complete series is final")
        // No figure yet: past the window nothing is asked; inside it, one more read for the figure, which changes nothing else.
        let old = source(toTheEnd + [beat(5, 77), beat(116, 66)])
        await refresh(ctx, at: pastTheFigureWindow + 14, old)
        XCTAssertEqual(old.calls, [])
        XCTAssertEqual(later.calls, oneFigureRead)
        XCTAssertEqual(storedBesidesTheFigure(s), others)
        XCTAssertNil(s.hkRecoveryStartBPM)

        let arrived = source(toTheEnd + [beat(-3, 118), beat(5, 77), beat(125, 66)])
        await refresh(ctx, at: 7300, arrived)
        XCTAssertEqual(s.hkRecoveryLaterBPM, 66)
        await refresh(ctx, at: 7400, arrived)
        XCTAssertEqual(arrived.calls, oneFigureRead, "once the figure is stored Health is not asked")
        XCTAssertEqual(storedBesidesTheFigure(s), others)
    }

    func test_readingsThatStopShort_areReadAgain_whateverTheTimeOfCompletion() async throws {
        let ctx = try makeContext()
        let s = session(ctx, completedAfter: 900)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(toTheEnd + fiveReadings + [beat(114, 100)]))
        XCTAssertEqual(s.hkRecoveryComplete, false, "114 seconds is more than a step short of 120")
        await refresh(ctx, at: 1800, source(toTheEnd + fiveReadings + [beat(115, 101)]))
        XCTAssertEqual(s.hkRecoveryComplete, true, "115 is within a step")
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.count, 24)
    }

    func test_aMeasuredSeriesNeverGetsShorter() async throws {
        let ctx = try makeContext()
        let s = session(ctx, completedAfter: 900)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(toTheEnd + fiveReadings + [beat(60, 120)]))
        let before = s.hkPostWorkoutHeartRateBPM
        await refresh(ctx, at: 1800, source(toTheEnd + fiveReadings))
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM, before)
    }

    func test_aReReadWithFewerReadings_leavesTheGraphAndEverythingReadWithIt() async throws {
        let ctx = try makeContext()
        let s = session(ctx, completedAfter: 900)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(cutOff + allTwoMinutes))
        XCTAssertEqual(s.hkGraphComplete, false)
        s.hkAvgHeartRate = 90; s.hkMaxHeartRate = 91; s.hkTotalCalories = 22; s.hkZone2Seconds = 33
        let before = stored(s) + ["\(s.hkZone1Seconds) \(s.hkZone3Seconds) \(s.hkZone4Seconds) \(s.hkZone5Seconds)"]
        await refresh(ctx, at: 1800, source([beat(-2400, 100), beat(-1800, 100)] + allTwoMinutes))
        XCTAssertEqual(stored(s) + ["\(s.hkZone1Seconds) \(s.hkZone3Seconds) \(s.hkZone4Seconds) \(s.hkZone5Seconds)"], before)
        XCTAssertEqual(s.hkGraphComplete, false)
    }

    func test_aSeriesStoredBefore_isKeptWhenTheReReadHasFewerReadingsThanItCertainlyHolds() async throws {
        let ctx = try makeContext()
        let s = storedBefore(ctx)
        s.hkHeartRateSeriesBPM = [110, 120, 130, 135, 138, 150, 150, 150]; s.hkHeartRateSeriesStepSeconds = 20
        let before = stored(s)
        // Two points of recovery and three of graph; the stored series certainly hold three and five.
        await refresh(ctx, at: 3600, source([beat(-2700, 100), beat(-2660, 101), beat(1, 90), beat(6, 91)]))
        XCTAssertEqual(stored(s), before)
    }

    func test_aSeriesStoredBeforeThisBuild_isReadAgainInsideTwoDays_andLeftAloneAfter() async throws {
        let ctx = try makeContext()
        let s = storedBefore(ctx)
        let before = stored(s)
        await HealthKitWorkoutSummarySyncService.refreshLinked(s, in: ctx, now: end.addingTimeInterval(49 * 3600),
                                                              source: source(toTheEnd + allTwoMinutes))
        XCTAssertEqual(stored(s), before, "older than two days")
        await refresh(ctx, at: 3600, source(toTheEnd + fiveReadings))
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.count, 3, "the repeats are gone")
        XCTAssertEqual(s.hkRecoveryComplete, false)
    }

    func test_aGraphThatStopsShort_isNotPadded_andIsReadAgainWithZonesAverageMaxAndCalories() async throws {
        let ctx = try makeContext()
        let s = session(ctx, completedAfter: 14)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(cutOff + allTwoMinutes))
        XCTAssertEqual(s.hkHeartRateSeriesBPM.count, 133, "20-second steps up to the reading a minute before the end")
        XCTAssertEqual(s.hkGraphComplete, false)
        s.hkAvgHeartRate = 90; s.hkMaxHeartRate = 91; s.hkTotalCalories = 22
        let zones = s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds

        await refresh(ctx, at: 600, source(toTheEnd + allTwoMinutes))
        XCTAssertEqual(s.hkHeartRateSeriesBPM.count, 135)
        XCTAssertEqual(s.hkGraphComplete, true)
        XCTAssertGreaterThan(s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds, zones)
        XCTAssertEqual([s.hkAvgHeartRate, s.hkMaxHeartRate, s.hkTotalCalories], [130, 150, 120])

        let after = stored(s), others = storedBesidesTheFigure(s), later = source(toTheEnd + [beat(5, 77), beat(116, 66)])
        await refresh(ctx, at: 7200, later)
        XCTAssertEqual(stored(s), after)
        // No figure yet: past the window nothing is asked; inside it, one more read for the figure, which changes nothing else.
        let old = source(toTheEnd + [beat(5, 77), beat(116, 66)])
        await refresh(ctx, at: pastTheFigureWindow + 14, old)
        XCTAssertEqual(old.calls, [])
        XCTAssertEqual(later.calls, oneFigureRead)
        XCTAssertEqual(storedBesidesTheFigure(s), others)
        XCTAssertNil(s.hkRecoveryStartBPM)

        let arrived = source(toTheEnd + [beat(-3, 118), beat(5, 77), beat(125, 66)])
        await refresh(ctx, at: 7300, arrived)
        XCTAssertEqual(s.hkRecoveryLaterBPM, 66)
        await refresh(ctx, at: 7400, arrived)
        XCTAssertEqual(arrived.calls, oneFigureRead, "once the figure is stored Health is not asked")
        XCTAssertEqual(storedBesidesTheFigure(s), others)
    }

    func test_anEmptyAverageAndMax_areFilled_andACompleteGraphIsKept() async throws {
        let ctx = try makeContext()
        let s = storedBefore(ctx)
        s.hkGraphComplete = true; s.hkRecoveryComplete = true
        s.hkAvgHeartRate = 0; s.hkMaxHeartRate = 0
        await refresh(ctx, at: 3600, source(toTheEnd + allTwoMinutes))
        XCTAssertEqual([s.hkAvgHeartRate, s.hkMaxHeartRate], [130, 150])
        XCTAssertEqual(s.hkHeartRateSeriesBPM, [99], "the rest is as stored")
        XCTAssertEqual(s.hkTotalCalories, 22)
    }
}

// MARK: - The re-read while the app is open

final class HealthKitRereadScheduleTests: XCTestCase {
    private let end = Date(timeIntervalSince1970: 1_790_000_000)

    private func date(completed: Double = 14, workoutEnd: Double? = 0, graph: Bool? = false, recovery: Bool? = false, now: Double) -> Double? {
        HealthKitWorkoutSummarySyncService.rereadDate(
            completedAt: end.addingTimeInterval(completed), workoutEnd: workoutEnd.map { end.addingTimeInterval($0) },
            graphComplete: graph, recoveryComplete: recovery, now: end.addingTimeInterval(now))?.timeIntervalSince(end)
    }

    func test_aJustCompletedSessionIsReadAgainAtTheWindowsEndPlusTenSeconds() {
        XCTAssertEqual(date(now: 14), 130)
        XCTAssertEqual(date(now: 129), 130, "asked again on return to the foreground")
        XCTAssertEqual(date(completed: -9, now: 0), 130, "completed before the workout ended")
        XCTAssertEqual(date(graph: true, now: 14), 130, "recovery still incomplete")
        XCTAssertEqual(date(recovery: true, now: 14), 130, "graph still incomplete")
        XCTAssertEqual(date(graph: nil, recovery: nil, now: 14), 130, "nothing recorded yet")
    }

    func test_nothingIsScheduled_onceThePassedMomentOrBothSeriesAreComplete_orWithoutAWorkout() {
        XCTAssertNil(date(now: 130), "the moment is now: the foreground refresh reads it")
        XCTAssertNil(date(now: 3600))
        XCTAssertNil(date(graph: true, recovery: true, now: 14))
        XCTAssertNil(date(workoutEnd: nil, now: 14))
        XCTAssertNil(date(completed: -49 * 3600, now: 14), "completed more than two days ago")
        XCTAssertNil(HealthKitWorkoutSummarySyncService.rereadDate(completedAt: nil, workoutEnd: end, graphComplete: nil,
                                                                   recoveryComplete: nil, now: end))
    }

    /// Structure: completing a session and coming to the foreground both ask for it.
    func test_completionAndForegroundScheduleTheReread() throws {
        XCTAssertTrue(try HealthKitSource.text("Features/Session/SessionView.swift").contains("scheduleReread(of: session, in: context)"))
        XCTAssertTrue(try HealthKitSource.text("App/ContentView.swift").contains("scheduleRereads(in: modelContext)"))
    }
}

// MARK: - Choosing and removing a session's workout by hand

@MainActor
final class WorkoutByHandTests: XCTestCase {

    private var container: ModelContainer!
    private var sandbox: DefaultsSandbox!
    private var calendar = Calendar.current
    /// Noon, so the days either side are unambiguous.
    private lazy var end = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_790_000_000))!

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        container = try BackupTestSupport.makeContainer()
        return ModelContext(container)
    }

    /// Ends `after` seconds after the session's completion, with its own calories.
    private func workout(endingAfter after: Double = 0, minutes: Double = 45, kcal: Double = 300) -> HKWorkout {
        let stop = end.addingTimeInterval(after)
        return HKWorkout(activityType: .traditionalStrengthTraining, start: stop.addingTimeInterval(-minutes * 60), end: stop,
                         duration: minutes * 60, totalEnergyBurned: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                         totalDistance: nil, metadata: nil)
    }

    private func beats(through w: HKWorkout, bpm: Double) -> [HKQuantitySample] {
        stride(from: w.startDate.timeIntervalSince1970, through: w.endDate.timeIntervalSince1970 + 120, by: 30).map {
            let t = Date(timeIntervalSince1970: $0)
            return HKQuantitySample(type: HKQuantityType(.heartRate),
                                    quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: bpm), start: t, end: t)
        }
    }

    private func session(_ ctx: ModelContext, completed: Date? = nil, label: String = "Push") -> Session {
        let done = completed ?? end
        let s = Session(date: done, status: .completed, weekIndex: 1, dayLabel: label, items: [])
        s.startedAt = done.addingTimeInterval(-45 * 60); s.completedAt = done
        ctx.insert(s)
        return s
    }

    private func values(_ s: Session) -> [String] {
        ["\(s.hkWorkoutUUID ?? "-")", "\(String(describing: s.hkWorkoutStart))", "\(String(describing: s.hkWorkoutEnd))",
         "\(s.hkDuration)", "\(s.hkActiveCalories)", "\(s.hkTotalCalories)", "\(s.hkAvgHeartRate)", "\(s.hkMaxHeartRate)",
         "\(s.hkZone1Seconds) \(s.hkZone2Seconds) \(s.hkZone3Seconds) \(s.hkZone4Seconds) \(s.hkZone5Seconds)",
         "\(s.hkHeartRateSeriesBPM) \(s.hkHeartRateSeriesStepSeconds)",
         "\(s.hkPostWorkoutHeartRateBPM) \(s.hkPostWorkoutHeartRateStepSeconds)",
         "\(String(describing: s.hkGraphComplete)) \(String(describing: s.hkRecoveryComplete))"]
    }

    private func assertNoWorkout(_ s: Session, file: StaticString = #filePath, line: UInt = #line) {
        let empty = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "x", items: [])
        XCTAssertEqual(values(s), values(empty), file: file, line: line)
    }

    private func link(_ w: HKWorkout, _ s: Session, _ ctx: ModelContext, _ source: FakeSource, moving: Bool = false) async throws -> String {
        switch try await HealthKitWorkoutSummarySyncService.link(w, to: s, in: ctx, moving: moving, source: source) {
        case .linked: return "linked"
        case .heldBy(let other): return "held by \(other.dayLabel ?? "")"
        }
    }

    func test_theList_isThatDayAndTheDayEitherSide_withTheOverlappingOnesFirst() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let during = workout(), partly = workout(endingAfter: -40 * 60, minutes: 20)
        let dayBefore = workout(endingAfter: -86_400), dayAfter = workout(endingAfter: 86_400)
        let sameDayLater = workout(endingAfter: 5 * 3600)
        let twoBefore = workout(endingAfter: -2 * 86_400), twoAfter = workout(endingAfter: 2 * 86_400)
        let other = session(ctx, completed: end.addingTimeInterval(86_400), label: "Pull")
        other.hkWorkoutUUID = dayAfter.uuid.uuidString
        s.hkWorkoutUUID = during.uuid.uuidString
        let source = FakeSource(workouts: [twoAfter, dayAfter, sameDayLater, partly, dayBefore, twoBefore, during], samples: [])
        let list = try await HealthKitWorkoutSummarySyncService.workoutChoices(for: s, in: ctx, source: source)
        XCTAssertEqual(list.map(\.id), [during, partly, dayBefore, sameDayLater, dayAfter].map(\.uuid))
        XCTAssertEqual(list.map(\.overlaps), [true, true, false, false, false])
        XCTAssertEqual(list.map(\.isCurrent), [true, false, false, false, false])
        XCTAssertEqual(list.map { $0.linkedElsewhere?.dayLabel }, [nil, nil, nil, nil, "Pull"])
    }

    func test_choosingAWorkout_replacesEveryValue_fromThatWorkout() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let first = workout(kcal: 300), second = workout(endingAfter: -86_400, minutes: 30, kcal: 111)
        _ = try await link(first, s, ctx, FakeSource(workouts: [first], samples: beats(through: first, bpm: 140)))
        XCTAssertFalse(s.hkPostWorkoutHeartRateBPM.isEmpty)
        XCTAssertGreaterThan(s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds, 0)

        let outcome = try await link(second, s, ctx, FakeSource(workouts: [second], samples: beats(through: second, bpm: 101)))
        XCTAssertEqual(outcome, "linked")
        XCTAssertEqual(s.hkWorkoutUUID, second.uuid.uuidString)
        XCTAssertEqual([s.hkWorkoutStart, s.hkWorkoutEnd], [second.startDate, second.endDate])
        XCTAssertEqual([s.hkDuration, s.hkActiveCalories, s.hkTotalCalories], [1800, 111, 231])
        XCTAssertEqual(s.hkHeartRateSeriesBPM.first, 101)
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.first, 101)
        XCTAssertEqual(s.hkWorkoutSetByHand, true)

        // A workout with no heart rate leaves no graph, zones or recovery from the one before.
        let bare = workout(endingAfter: 3600)
        _ = try await link(bare, s, ctx, FakeSource(workouts: [bare], samples: []))
        XCTAssertEqual(s.hkHeartRateSeriesBPM, [])
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM, [])
        XCTAssertEqual(s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds, 0)
        XCTAssertNil(s.hkGraphComplete)
        XCTAssertNil(s.hkRecoveryComplete)
    }

    func test_aWorkoutAnotherSessionHolds_isMovedOnlyWhenConfirmed() async throws {
        let ctx = try makeContext()
        let w = workout()
        let holder = session(ctx, label: "Pull"), s = session(ctx)
        let bystander = session(ctx, label: "Legs")
        let source = FakeSource(workouts: [w], samples: beats(through: w, bpm: 130))
        _ = try await link(w, holder, ctx, source)
        let theirs = workout(endingAfter: 7200)
        _ = try await link(theirs, bystander, ctx, FakeSource(workouts: [theirs], samples: []))
        let before = [values(holder), values(s), values(bystander)]

        let asked = try await link(w, s, ctx, source)
        XCTAssertEqual(asked, "held by Pull")
        XCTAssertEqual([values(holder), values(s), values(bystander)], before, "asking changes nothing")
        XCTAssertNil(s.hkWorkoutSetByHand)

        let moved = try await link(w, s, ctx, source, moving: true)
        XCTAssertEqual(moved, "linked")
        XCTAssertEqual(s.hkWorkoutUUID, w.uuid.uuidString)
        assertNoWorkout(holder)
        XCTAssertEqual(holder.hkWorkoutSetByHand, true, "or the search would give it another one")
        XCTAssertEqual(values(bystander), before[2])
        XCTAssertFalse(ctx.hasChanges, "saved")
    }

    func test_removingAWorkout_clearsTheLinkAndEveryValue() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let w = workout()
        _ = try await link(w, s, ctx, FakeSource(workouts: [w], samples: beats(through: w, bpm: 130)))
        try HealthKitWorkoutSummarySyncService.removeWorkout(from: s, in: ctx)
        assertNoWorkout(s)
        XCTAssertEqual(s.hkWorkoutSetByHand, true)
        XCTAssertFalse(ctx.hasChanges, "saved")
    }

    func test_afterARemoval_nothingLinksAWorkoutAgain() async throws {
        let ctx = try makeContext()
        let done = Date().addingTimeInterval(-3600)
        let s = session(ctx, completed: done)
        let w = HKWorkout(activityType: .traditionalStrengthTraining, start: done.addingTimeInterval(-2700), end: done)
        try HealthKitWorkoutSummarySyncService.removeWorkout(from: s, in: ctx)
        let source = FakeSource(workouts: [w], samples: [])
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source)   // Complete, or the auto-finish
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx, source: source)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: source)
        assertNoWorkout(s)
        XCTAssertEqual(source.calls, [], "Health is not asked")
    }

    func test_afterAChoice_theMatchRetryAndRefreshKeepIt() async throws {
        let ctx = try makeContext()
        let done = Date().addingTimeInterval(-3600)
        let s = session(ctx, completed: done)
        let chosen = HKWorkout(activityType: .walking, start: done.addingTimeInterval(-86_400), end: done.addingTimeInterval(-84_000))
        let better = HKWorkout(activityType: .traditionalStrengthTraining, start: done.addingTimeInterval(-2700), end: done)
        let source = FakeSource(workouts: [better, chosen], samples: [])
        _ = try await link(chosen, s, ctx, source)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source)
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx, source: source)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: source)
        XCTAssertEqual(s.hkWorkoutUUID, chosen.uuid.uuidString)
        XCTAssertFalse(source.calls.contains("workouts"))
    }

    func test_theAutomaticMatch_leavesAWorkoutThatAnotherSessionHolds() async throws {
        let ctx = try makeContext()
        let w = workout()
        let holder = session(ctx, label: "Pull")
        holder.hkWorkoutUUID = w.uuid.uuidString
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: FakeSource(workouts: [w], samples: []))
        XCTAssertNil(s.hkWorkoutUUID)
        XCTAssertEqual(holder.hkWorkoutUUID, w.uuid.uuidString)
        let free = workout(minutes: 20)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: FakeSource(workouts: [w, free], samples: []))
        XCTAssertEqual(s.hkWorkoutUUID, free.uuid.uuidString, "the next best one is still taken")
    }

    func test_aRemovalOrChoiceMadeWhileTheSearchIsReading_stands() async throws {
        let ctx = try makeContext()
        let w = workout()
        let removed = session(ctx)
        let source = FakeSource(workouts: [w], samples: beats(through: w, bpm: 130))
        source.duringStats = { MainActor.assumeIsolated { try? HealthKitWorkoutSummarySyncService.removeWorkout(from: removed, in: ctx) } }
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(removed, in: ctx, source: source)
        assertNoWorkout(removed)

        let chosen = session(ctx, label: "Pull")
        let mine = UUID().uuidString
        let again = FakeSource(workouts: [w], samples: beats(through: w, bpm: 130))
        again.duringStats = { MainActor.assumeIsolated { chosen.hkWorkoutUUID = mine; chosen.hkWorkoutSetByHand = true } }
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(chosen, in: ctx, source: again)
        XCTAssertEqual(chosen.hkWorkoutUUID, mine)
        XCTAssertEqual(chosen.hkHeartRateSeriesBPM, [])
    }

    func test_aChangeMadeWhileARefreshIsReading_getsNothingFromTheOldWorkout() async throws {
        let ctx = try makeContext()
        let done = Date().addingTimeInterval(-3600)
        let w = HKWorkout(activityType: .traditionalStrengthTraining, start: done.addingTimeInterval(-2700), end: done)
        let s = session(ctx, completed: done)
        s.hkWorkoutUUID = w.uuid.uuidString
        let source = FakeSource(workouts: [w], samples: beats(through: w, bpm: 130))
        source.duringStats = { MainActor.assumeIsolated { try? HealthKitWorkoutSummarySyncService.removeWorkout(from: s, in: ctx) } }
        await HealthKitWorkoutSummarySyncService.refreshLinked(s, in: ctx, source: source)
        assertNoWorkout(s)
    }

    func test_aChoiceThatCannotBeRead_changesNothing() async throws {
        let ctx = try makeContext()
        let old = workout(), new = workout(endingAfter: 3600)
        let holder = session(ctx, label: "Pull"), s = session(ctx)
        _ = try await link(old, s, ctx, FakeSource(workouts: [old], samples: beats(through: old, bpm: 130)))
        _ = try await link(new, holder, ctx, FakeSource(workouts: [new], samples: []))
        let before = [values(s), values(holder)]
        let source = FakeSource(workouts: [new], samples: [])
        source.statsFail = true
        do {
            _ = try await link(new, s, ctx, source, moving: true)
            XCTFail("the read failed")
        } catch {}
        XCTAssertEqual([values(s), values(holder)], before)
    }

    func test_heartRateThatCannotBeRead_stopsAChoice_butNotTheAutomaticLink() async throws {
        let ctx = try makeContext()
        let old = workout(), new = workout(endingAfter: 3600)
        let s = session(ctx)
        _ = try await link(old, s, ctx, FakeSource(workouts: [old], samples: beats(through: old, bpm: 130)))
        let before = values(s)
        let source = FakeSource(workouts: [new], samples: [])
        source.samplesFail = true
        do {
            _ = try await link(new, s, ctx, source)
            XCTFail("the heart rate could not be read")
        } catch {}
        XCTAssertEqual(values(s), before)

        let fresh = session(ctx, label: "Pull")
        let during = workout(minutes: 30)
        let failing = FakeSource(workouts: [during], samples: [])
        failing.samplesFail = true
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(fresh, in: ctx, source: failing)
        XCTAssertEqual(fresh.hkWorkoutUUID, during.uuid.uuidString, "as before: the link and calories are kept")
        XCTAssertEqual(fresh.hkActiveCalories, 300)
    }

    private func twin(of w: HKWorkout, _ type: HKWorkoutActivityType, endingAfter extra: Double = 0) -> HKWorkout {
        HKWorkout(activityType: type, start: w.startDate, end: w.endDate.addingTimeInterval(extra))
    }

    /// Two workouts alike in everything but their UUIDs: the first in UUID order first.
    private func inUUIDOrder(_ a: HKWorkout, _ b: HKWorkout) -> [HKWorkout] {
        [a, b].sorted { $0.uuid.uuidString < $1.uuid.uuidString }
    }

    func test_oneWorkoutHeldTwice_isListedOnce_strengthFirst_thenTheLaterEnd_thenUUID() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        // Strength training wins though the other ends later.
        let strength = workout(), renamed = twin(of: strength, .walking, endingAfter: 0.2)
        // Neither is strength training: the later end.
        let walk = twin(of: workout(endingAfter: 3 * 3600), .walking)
        // Second in UUID order, so only its later end can put it first.
        var ride = twin(of: walk, .cycling, endingAfter: 0.2)
        while ride.uuid.uuidString < walk.uuid.uuidString { ride = twin(of: walk, .cycling, endingAfter: 0.2) }
        let one = workout(endingAfter: 5 * 3600)
        let pair = inUUIDOrder(one, twin(of: one, .traditionalStrengthTraining))
        let apart = workout(endingAfter: 3 * 3600 + 2)
        for workouts in [[strength, renamed, walk, ride, apart] + pair, ([strength, renamed, walk, ride, apart] + pair).reversed()] {
            let list = try await HealthKitWorkoutSummarySyncService.workoutChoices(for: s, in: ctx,
                                                                                  source: FakeSource(workouts: workouts, samples: []))
            XCTAssertEqual(list.map(\.id), [strength.uuid, ride.uuid, apart.uuid, pair[0].uuid], "two seconds later is another workout")
        }
    }

    func test_theTwinOfAHeldWorkout_isTheSameWorkout() async throws {
        let ctx = try makeContext()
        let one = workout()
        let pair = inUUIDOrder(one, twin(of: one, .traditionalStrengthTraining))
        let second = pair[0], first = pair[1]   // the list shows `second`; the other session holds `first`
        let holder = session(ctx, label: "Pull"), s = session(ctx)
        _ = try await link(first, holder, ctx, FakeSource(workouts: [first], samples: []))
        let source = FakeSource(workouts: [first, second], samples: [])

        let list = try await HealthKitWorkoutSummarySyncService.workoutChoices(for: s, in: ctx, source: source)
        XCTAssertEqual(list.map(\.id), [second.uuid])
        XCTAssertEqual(list.first?.linkedElsewhere?.dayLabel, "Pull")
        let mine = try await HealthKitWorkoutSummarySyncService.workoutChoices(for: holder, in: ctx, source: source)
        XCTAssertEqual(mine.map(\.isCurrent), [true])

        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source)
        XCTAssertNil(s.hkWorkoutUUID, "the automatic search does not take the twin")
        let asked = try await link(second, s, ctx, source)
        XCTAssertEqual(asked, "held by Pull")
        let moved = try await link(second, s, ctx, source, moving: true)
        XCTAssertEqual(moved, "linked")
        assertNoWorkout(holder)
    }

    func test_theAutomaticMatch_takesTheTwinTheListWouldShow() async throws {
        let one = workout()
        let pair = inUUIDOrder(one, twin(of: one, .traditionalStrengthTraining))
        for workouts in [pair, pair.reversed()] {
            let ctx = try makeContext()
            let s = session(ctx)
            await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: FakeSource(workouts: workouts, samples: []))
            XCTAssertEqual(s.hkWorkoutUUID, pair[0].uuid.uuidString)
        }
    }

    func test_aRemovedWorkout_stillCountsForWhichSessionADayShows() {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        XCTAssertFalse(WorkoutMetricsVisibility.hasWorkoutMark(s))
        s.hkWorkoutSetByHand = true
        XCTAssertTrue(WorkoutMetricsVisibility.hasWorkoutMark(s))
    }

    // MARK: Backups

    private func storeWithEveryState() throws -> ModelContext {
        let ctx = try makeContext()
        try PopulatedStoreBuilder.build(in: ctx)
        let sessions = try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\.date)]))
        XCTAssertGreaterThanOrEqual(sessions.count, 3)
        for s in sessions { s.hkWorkoutSetByHand = nil }
        sessions[0].hkWorkoutSetByHand = true                                  // chosen
        sessions[1].hkWorkoutSetByHand = true; sessions[1].hkWorkoutUUID = nil // removed
        try ctx.save()
        return ctx
    }

    private func states(_ ctx: ModelContext) throws -> [String] {
        try ctx.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\.date)]))
            .map { "\(String(describing: $0.hkWorkoutSetByHand)) \($0.hkWorkoutUUID ?? "-")" }
    }

    private func object(_ url: URL) throws -> [String: Any] {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        root["exportedAt"] = nil
        root["metadata"] = nil
        return root
    }

    private func export(_ ctx: ModelContext) throws -> URL {
        let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ctx, fileName: "byhand-\(UUID().uuidString).json").url
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func test_theManualChoice_survivesExportRestoreExport() throws {
        let source = try storeWithEveryState()
        let first = try export(source)
        let fresh = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: first, modelContainer: fresh, applyingDeviceSideEffects: false)
        let second = try export(ModelContext(fresh))
        XCTAssertEqual(try states(ModelContext(fresh)), try states(source))
        let a = try XCTUnwrap(try object(first)["sessions"] as? [[String: Any]])
        let b = try XCTUnwrap(try object(second)["sessions"] as? [[String: Any]])
        XCTAssertEqual(a.compactMap { $0["hkWorkoutSetByHand"] as? Bool }, [true, true])
        XCTAssertEqual(NSArray(array: a.sorted { "\($0["id"] ?? "")" < "\($1["id"] ?? "")" }),
                       NSArray(array: b.sorted { "\($0["id"] ?? "")" < "\($1["id"] ?? "")" }))
    }

    func test_aBackupWithoutTheKey_restoresAsNeverTouched() throws {
        let source = try storeWithEveryState()
        let url = try export(source)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        root["sessions"] = try XCTUnwrap(root["sessions"] as? [[String: Any]]).map { session in
            var s = session; s["hkWorkoutSetByHand"] = nil; return s
        }
        try JSONSerialization.data(withJSONObject: root).write(to: url)
        let fresh = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: fresh, applyingDeviceSideEffects: false)
        XCTAssertTrue(try ModelContext(fresh).fetch(FetchDescriptor<Session>()).allSatisfy { $0.hkWorkoutSetByHand == nil })
    }
}

// MARK: - Sources that write one reading every minute or two

@MainActor
final class HealthKitSparseSourceTests: XCTestCase {

    private var container: ModelContainer!
    private let end = Date(timeIntervalSince1970: 1_790_000_040)   // the start of a clock minute
    private var mine: HKWorkout!

    override func setUp() async throws {
        mine = HKWorkout(activityType: .traditionalStrengthTraining, start: end.addingTimeInterval(-45 * 60), end: end)
    }

    private func makeContext() throws -> ModelContext {
        container = try BackupTestSupport.makeContainer()
        return ModelContext(container)
    }

    private func reading(_ offset: Double, _ bpm: Double, _ source: String = "a") -> HeartReading {
        HeartReading(date: end.addingTimeInterval(offset), bpm: bpm, source: source)
    }

    private func every(_ step: Double, from: Double, through: Double, bpm: Double = 130, source: String = "a") -> [HeartReading] {
        stride(from: from, through: through, by: step).map { reading($0, bpm, source) }
    }

    private func source(_ readings: [HeartReading]) -> FakeSource {
        let s = FakeSource(workouts: [mine], samples: [])
        s.readings = readings
        return s
    }

    private func synced(_ ctx: ModelContext, _ readings: [HeartReading]) async -> Session {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.startedAt = end.addingTimeInterval(-45 * 60); s.completedAt = end.addingTimeInterval(600)
        ctx.insert(s)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(readings))
        return s
    }

    private func refresh(_ ctx: ModelContext, _ source: FakeSource) async {
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: end.addingTimeInterval(3600), source: source)
    }

    func test_aMinuteTwoSourcesReported_countsOnce_asTheirMean() {
        let pair = HeartReadings.merged([reading(10, 100, "a"), reading(40, 120, "b"), reading(70, 90, "a")])
        XCTAssertEqual(pair.map(\.bpm), [110, 90])
        let dense = every(5, from: 0, through: 55, bpm: 140) + [reading(30, 120, "b")]
        let merged = HeartReadings.merged(dense)
        XCTAssertEqual(merged.count, 12, "the denser source keeps its readings")
        XCTAssertEqual(Set(merged.map(\.bpm)), [130])
        let one = every(5, from: 0, through: 55)
        XCTAssertEqual(HeartReadings.merged(one), one, "one source is left as it is")
    }

    func test_theTypicalGap_isTheMedian() {
        XCTAssertEqual(HeartReadings.typicalGap([0.0, 90, 180, 270, 900].map { reading($0, 1) }), 90)
        XCTAssertEqual(HeartReadings.typicalGap([0.0, 60, 180].map { reading($0, 1) }), 90)
        XCTAssertNil(HeartReadings.typicalGap([reading(0, 1)]))
    }

    func test_aSparseGraphWithinOneGapOfTheEnd_isComplete_andNotReadAgain() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, every(90, from: -2700, through: -90) + [reading(5, 120), reading(100, 100)])
        XCTAssertEqual(s.hkGraphComplete, true, "90 seconds short, with a reading every 90 seconds")
        XCTAssertEqual(s.hkRecoveryComplete, true)
        let later = source(every(5, from: -2700, through: 120))
        let others = storedBesidesTheFigure(s)
        XCTAssertNil(s.hkRecoveryStartBPM)
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: end.addingTimeInterval(pastTheFigureWindow + 600), source: later)
        XCTAssertEqual(later.calls, [], "past the window Health is not asked")

        // One more read, for the figure; it is there, so nothing is asked after that.
        await refresh(ctx, later)
        XCTAssertEqual(later.calls, oneFigureRead)
        XCTAssertEqual(s.hkRecoveryLaterSeconds, 120)
        XCTAssertEqual(storedBesidesTheFigure(s), others)
        await refresh(ctx, later)
        XCTAssertEqual(later.calls, oneFigureRead, "Health is not asked again")
        XCTAssertEqual(storedBesidesTheFigure(s), others)
    }

    func test_aSparseGraphMoreThanOneGapShort_isReadAgain() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, every(90, from: -2700, through: -180))
        XCTAssertEqual(s.hkGraphComplete, false)
    }

    func test_aDenseGraphAMinuteShort_isReadAgain() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, every(5, from: -2700, through: -60))
        XCTAssertEqual(s.hkGraphComplete, false)
    }

    func test_fewerThanSixReadingsAfterTheWorkout_areCounted_andNotDrawn() async throws {
        let ctx = try makeContext()
        let during = every(90, from: -2700, through: -90)
        let s = await synced(ctx, during + [reading(10, 122), reading(100, 104)])
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM, Array(repeating: 122, count: 12) + Array(repeating: 104, count: 9),
                       "5-second points up to the last reading, at 100 seconds, and none after it")
        XCTAssertEqual(s.hkPostWorkoutHeartRateStepSeconds, 5)
        XCTAssertEqual(s.hkRecoverySampleCount, 2)
        XCTAssertEqual(RecoveryDisplay.of(s), .notRecorded)

        let five = await synced(try makeContext(), during + [1.0, 20, 40, 60, 80].map { reading($0, 110) })
        XCTAssertEqual(RecoveryDisplay.of(five), .notRecorded)
        let six = await synced(try makeContext(), during + [1.0, 20, 40, 60, 80, 100].map { reading($0, 110) })
        XCTAssertEqual(RecoveryDisplay.of(six), .graph)
        XCTAssertEqual(six.hkRecoverySampleCount, 6)
    }

    func test_twoSources_areCountedOnce_inWhatIsStored() async throws {
        let ctx = try makeContext()
        let during = every(60, from: -2700, through: -60, bpm: 140, source: "a") + every(60, from: -2690, through: -50, bpm: 120, source: "b")
        let s = await synced(ctx, during + [reading(5, 100, "a"), reading(20, 80, "b")])
        XCTAssertEqual(Set(s.hkHeartRateSeriesBPM), [130])
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM, [90, 90])
        XCTAssertEqual(s.hkRecoverySampleCount, 1)
    }

    func test_aRecoveryReReadWithFewerReadings_isNotTaken() async throws {
        let ctx = try makeContext()
        let during = every(5, from: -2700, through: -5)
        let s = await synced(ctx, during + [1.0, 4, 7, 10].map { reading($0, 150) })
        XCTAssertEqual(s.hkRecoveryComplete, false)
        await refresh(ctx, source(during + [reading(1, 90), reading(60, 80)]))
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM, [150, 150, 150])
        await refresh(ctx, source(during + [1.0, 4, 7, 10, 117].map { reading($0, 140) }))
        XCTAssertEqual(s.hkRecoverySampleCount, 5)
        XCTAssertEqual(s.hkRecoveryComplete, true)
    }

    func test_whatTheRecoveryPartShows() {
        func shows(_ series: [Double], counted: Int? = nil, after: Double = 3600) -> RecoveryDisplay {
            RecoveryDisplay.of(series: series, step: 5, counted: counted, workoutEnd: end, now: end.addingTimeInterval(after))
        }
        XCTAssertEqual(shows([1, 2, 3, 4, 5, 6]), .graph, "stored before readings were counted: runs of equal values")
        XCTAssertEqual(shows([1, 1, 1, 1, 2, 2, 2, 2]), .notRecorded)
        XCTAssertEqual(shows([1, 1, 1, 1, 2, 2, 2, 2], counted: 8), .graph, "the count wins")
        XCTAssertEqual(shows([]), .notRecorded)
        XCTAssertEqual(shows([], after: 60), .nothing, "the two minutes are not over")
    }
}

// MARK: - Health with no value to give

@MainActor
final class HealthKitNoValueTests: XCTestCase {

    private var container: ModelContainer!
    private let done = Date().addingTimeInterval(-3600)
    private lazy var mine = HKWorkout(activityType: .traditionalStrengthTraining, start: done.addingTimeInterval(-45 * 60), end: done,
                                      duration: 45 * 60, totalEnergyBurned: HKQuantity(unit: .kilocalorie(), doubleValue: 300),
                                      totalDistance: nil, metadata: nil)

    private func makeContext() throws -> ModelContext {
        container = try BackupTestSupport.makeContainer()
        return ModelContext(container)
    }

    private func session(_ ctx: ModelContext) -> Session {
        let s = Session(date: done, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.startedAt = done.addingTimeInterval(-45 * 60); s.completedAt = done
        ctx.insert(s)
        return s
    }

    private func beats(_ from: Double, _ through: Double) -> [HeartReading] {
        stride(from: from, through: through, by: 10).map { HeartReading(date: done.addingTimeInterval($0), bpm: 130, source: "a") }
    }

    /// A workout with heart rate through it and after it, and no resting heart rate in Health.
    private func source(_ readings: [HeartReading]? = nil, restingHR: Double? = nil) -> FakeSource {
        let s = FakeSource(workouts: [mine], samples: [], restingHR: restingHR)
        s.readings = readings ?? beats(-2700, 120)
        return s
    }

    private func zoneTotal(_ s: Session) -> Double {
        s.hkZone1Seconds + s.hkZone2Seconds + s.hkZone3Seconds + s.hkZone4Seconds + s.hkZone5Seconds
    }

    private func assertAllRead(_ s: Session, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(s.hkWorkoutUUID, mine.uuid.uuidString, "linked", file: file, line: line)
        XCTAssertFalse(s.hkHeartRateSeriesBPM.isEmpty, "graph", file: file, line: line)
        XCTAssertGreaterThan(zoneTotal(s), 0, "zones", file: file, line: line)
        XCTAssertFalse(s.hkPostWorkoutHeartRateBPM.isEmpty, "recovery", file: file, line: line)
    }

    func test_noRestingHeartRate_aChoiceByHandReadsEverything() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: source())
        assertAllRead(s)
    }

    func test_noRestingHeartRate_theAutomaticLinkReadsEverything() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source())
        assertAllRead(s)
    }

    func test_noRestingHeartRate_theRetryReadsEverything() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx, source: source())
        assertAllRead(s)
    }

    func test_noRestingHeartRate_theRefreshFillsEverything() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        s.hkWorkoutUUID = mine.uuid.uuidString
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: source())
        assertAllRead(s)
    }

    func test_noRestingHeartRate_givesThePercentOfMaxZones() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let src = FakeSource(workouts: [mine], samples: [], restingHR: nil, birth: DateComponents(year: 1990, month: 1, day: 1))
        src.readings = beats(-2700, 120)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: src)
        // Every reading is 130 against the stand-in maximum of 150 this source reports: 87%, zone 4.
        XCTAssertEqual(s.hkZone4Seconds, zoneTotal(s))
        XCTAssertGreaterThan(s.hkZone4Seconds, 0)
    }

    func test_neverAskedForRestingHeartRate_isNoValue() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let src = source(restingHR: 55)
        src.notAsked = ["rhr"]
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: src)
        assertAllRead(s)
    }

    func test_neverAskedForRestingEnergy_linksWithActiveCalories() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let src = source(restingHR: 55)
        src.notAsked = ["basal"]
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: src)
        assertAllRead(s)
        XCTAssertEqual([s.hkActiveCalories, s.hkTotalCalories], [300, 300])
    }

    func test_neverAskedForHeartRate_linksWithTheCalories() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        let src = source(restingHR: 55)
        src.notAsked = ["stats", "samples", "rhr"]
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: src)
        XCTAssertEqual(s.hkWorkoutUUID, mine.uuid.uuidString)
        XCTAssertEqual([s.hkActiveCalories, s.hkTotalCalories], [300, 420])
        XCTAssertEqual(s.hkHeartRateSeriesBPM, [])
    }

    func test_aLockedPhone_isStillAFailedRead() async throws {
        for read in ["basal", "stats", "samples", "rhr"] {
            let ctx = try makeContext()
            let s = session(ctx)
            let src = source(restingHR: 55)
            src.locked = [read]
            do {
                _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: src)
                XCTFail("\(read) could not be read")
            } catch {}
            XCTAssertNil(s.hkWorkoutUUID, read)
        }
    }

    func test_tooFewReadingsForAGraph_stillGivesTheRecovery() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: source(beats(10, 120), restingHR: 55))
        XCTAssertEqual(s.hkHeartRateSeriesBPM, [])
        XCTAssertFalse(s.hkPostWorkoutHeartRateBPM.isEmpty)
    }

    func test_aRereadWithNoRestingEnergy_keepsTheStoredTotal() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(beats(-2700, -600), restingHR: 55))
        XCTAssertEqual(s.hkTotalCalories, 420)
        XCTAssertEqual(s.hkGraphComplete, false)
        let later = source(restingHR: 55)
        later.basal = []
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: later)
        XCTAssertEqual(s.hkGraphComplete, true, "the graph was read again")
        XCTAssertEqual(s.hkTotalCalories, 420)
    }
}

// MARK: - The recovery figure in backups

@MainActor
final class RecoveryFigureBackupTests: XCTestCase {

    private var container: ModelContainer!
    private var sandbox: DefaultsSandbox!
    private let keys = ["hkRecoveryStartBPM", "hkRecoveryLaterBPM", "hkRecoveryLaterSeconds"]

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    /// Two sessions: the first with a figure, the second without.
    private func store() throws -> ModelContext {
        container = try BackupTestSupport.makeContainer()
        let ctx = ModelContext(container)
        for (i, label) in ["with", "without"].enumerated() {
            let s = Session(date: Date(timeIntervalSince1970: 1_790_000_000 + Double(i) * 86_400), status: .completed,
                            weekIndex: 1, dayLabel: label, items: [])
            s.completedAt = s.date
            if i == 0 { s.hkRecoveryStartBPM = 115; s.hkRecoveryLaterBPM = 107; s.hkRecoveryLaterSeconds = 140 }
            ctx.insert(s)
        }
        try ctx.save()
        return ctx
    }

    private func export(_ ctx: ModelContext) throws -> [[String: Any]] {
        try exportFile(ctx).sessions
    }

    private func exportFile(_ ctx: ModelContext) throws -> (url: URL, sessions: [[String: Any]]) {
        let url = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ctx, fileName: "figure-\(UUID().uuidString).json").url
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let sessions = try XCTUnwrap(root["sessions"] as? [[String: Any]])
        return (url, sessions.sorted { "\($0["date"] ?? "")" < "\($1["date"] ?? "")" })
    }

    func test_theFigure_survivesExportRestoreExport() throws {
        let first = try exportFile(try store())
        let fresh = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: first.url, modelContainer: fresh, applyingDeviceSideEffects: false)
        let second = try export(ModelContext(fresh))
        XCTAssertEqual(keys.map { second[0][$0] as? Double }, [115, 107, 140])
        XCTAssertEqual(NSArray(array: first.sessions), NSArray(array: second))
    }

    func test_anUnsetFigure_isAbsentFromTheBackup() throws {
        let sessions = try export(try store())
        XCTAssertEqual(keys.map { sessions[0][$0] != nil }, [true, true, true])
        XCTAssertEqual(keys.map { sessions[1][$0] != nil }, [false, false, false])
    }
}

// MARK: - The recovery figure

@MainActor
final class HealthKitRecoveryFigureTests: XCTestCase {

    private var container: ModelContainer!
    /// The start of a clock minute, an hour ago: recent, with every window after it over.
    private let end = Date(timeIntervalSinceReferenceDate: ((Date().timeIntervalSinceReferenceDate - 3600) / 60).rounded(.down) * 60)
    private lazy var mine = workout(endingAt: end)

    private func workout(endingAt stop: Date) -> HKWorkout {
        HKWorkout(activityType: .traditionalStrengthTraining, start: stop.addingTimeInterval(-45 * 60), end: stop)
    }

    private func makeContext() throws -> ModelContext {
        container = try BackupTestSupport.makeContainer()
        return ModelContext(container)
    }

    private func reading(_ offset: Double, _ bpm: Double, _ source: String = "a") -> HeartReading {
        HeartReading(date: end.addingTimeInterval(offset), bpm: bpm, source: source)
    }

    private func source(_ readings: [HeartReading], _ workouts: [HKWorkout]? = nil) -> FakeSource {
        let s = FakeSource(workouts: workouts ?? [mine], samples: [])
        s.readings = readings
        return s
    }

    /// Every two minutes: the last inside the workout 1:40 before its end, then +0:20, +2:20 and +5:10.
    private var sparse: [HeartReading] {
        stride(from: -2500.0, through: -100, by: 120).map { reading($0, 115) }
            + [reading(20, 111), reading(140, 107), reading(310, 99)]
    }

    private var dense: [HeartReading] {
        stride(from: -2700.0, through: 0, by: 5).map { reading($0, 150) }
            + stride(from: 5.0, through: 400, by: 5).map { reading($0, 150 - $0 / 5) }
    }

    private func session(_ ctx: ModelContext, completed: Date? = nil) -> Session {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.startedAt = end.addingTimeInterval(-45 * 60); s.completedAt = completed ?? end.addingTimeInterval(60)
        ctx.insert(s)
        return s
    }

    private func synced(_ ctx: ModelContext, _ readings: [HeartReading]) async -> Session {
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source(readings))
        return s
    }

    private func figure(_ s: Session) -> [Double?] { [s.hkRecoveryStartBPM, s.hkRecoveryLaterBPM, s.hkRecoveryLaterSeconds] }

    private func refresh(_ ctx: ModelContext, _ src: FakeSource, now: Date? = nil) async {
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, now: now ?? Date(), source: src)
    }

    func test_linkingFromHistory_readsTheFigureAtAnyAge() async throws {
        let ctx = try makeContext()
        let later = end.addingTimeInterval(30 * 86_400)
        let automatic = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(automatic, in: ctx, now: later, source: source(sparse))
        XCTAssertNotNil(automatic.hkWorkoutUUID)
        XCTAssertEqual(figure(automatic), [nil, nil, nil], "not by itself")

        let second = try makeContext()
        let tapped = session(second)
        await HealthKitWorkoutSummarySyncService.linkFromHistory(tapped, in: second, now: later, source: source(sparse))
        XCTAssertEqual(figure(tapped), [115, 107, 240])
    }

    func test_theLinkButton_linksFromHistory() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: root.appendingPathComponent("Features/History/HistoryView.swift"), encoding: .utf8)
        let label = try XCTUnwrap(view.range(of: "Label(\"Link Apple Health metrics\""))
        let button = try XCTUnwrap(view[..<label.lowerBound].range(of: "Button {", options: .backwards))
        XCTAssertTrue(view[button.lowerBound..<label.lowerBound].contains("HealthKitWorkoutSummarySyncService.linkFromHistory(s, in: context)"))
    }

    func test_aReadingEveryTwoMinutes_takesTheFirstAtLeastTwoMinutesAfter() async throws {
        let s = await synced(try makeContext(), sparse)
        XCTAssertEqual(figure(s), [115, 107, 240])
    }

    func test_aDenseSource_takesTheReadingAtTwoMinutes() async throws {
        let s = await synced(try makeContext(), dense)
        XCTAssertEqual(figure(s), [150, 126, 120])
    }

    func test_nothingAfterTheEnd_givesNoFigure() async throws {
        let s = await synced(try makeContext(), sparse.filter { $0.date <= end })
        XCTAssertNotNil(s.hkWorkoutUUID)
        XCTAssertEqual(figure(s), [nil, nil, nil])
    }

    func test_aLaterReadingPastSevenMinutes_givesNoFigure() {
        XCTAssertNil(RecoveryFigure.of(during: [reading(-60, 120), reading(0, 120)], after: [reading(421, 100)], end: end))
        XCTAssertNotNil(RecoveryFigure.of(during: [reading(-60, 120), reading(0, 120)], after: [reading(420, 100)], end: end))
    }

    func test_aLastReadingMoreThanOneGapBeforeTheEnd_givesNoFigure() {
        let after = [reading(130, 100)]
        XCTAssertNil(RecoveryFigure.of(during: [reading(-181, 120), reading(-121, 121)], after: after, end: end))
        XCTAssertEqual(RecoveryFigure.of(during: [reading(-120, 120), reading(-60, 121)], after: after, end: end)?.start, 121)
    }

    func test_twoSourcesInOneMinute_countOnce_inTheFigure() async throws {
        let s = await synced(try makeContext(), sparse + [reading(141, 117, "b")])
        XCTAssertEqual(s.hkRecoveryLaterBPM, 112)
    }

    func test_theLaterReadingArrivingAfterwards_isTakenByTheRefresh_andIsThenFinal() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, sparse.filter { $0.date <= end })
        await refresh(ctx, source(sparse))
        XCTAssertEqual(figure(s), [115, 107, 240])
        await refresh(ctx, source(sparse.map { HeartReading(date: $0.date, bpm: $0.bpm + 5, source: $0.source) }))
        XCTAssertEqual(figure(s), [115, 107, 240], "once stored it is final")
        await refresh(ctx, source([]))
        XCTAssertEqual(figure(s), [115, 107, 240], "never replaced with nothing")
    }

    func test_theRefreshTakesTheFigure_evenWithBothSeriesComplete() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, dense)
        XCTAssertEqual([s.hkGraphComplete, s.hkRecoveryComplete], [true, true])
        s.hkRecoveryStartBPM = nil; s.hkRecoveryLaterBPM = nil; s.hkRecoveryLaterSeconds = nil
        await refresh(ctx, source(dense))
        XCTAssertEqual(figure(s), [150, 126, 120])
    }

    func test_theRetryOfAnUnlinkedSession_takesTheFigure() async throws {
        let ctx = try makeContext()
        let s = session(ctx)
        await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: ctx, source: source(sparse))
        XCTAssertEqual(figure(s), [115, 107, 240])
    }

    func test_aSessionOlderThanTwoDays_getsTheFigureOnlyByHand() async throws {
        let ctx = try makeContext()
        let later = end.addingTimeInterval(72 * 3600)
        let unlinked = session(ctx)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(unlinked, in: ctx, now: later, source: source(sparse))
        XCTAssertNotNil(unlinked.hkWorkoutUUID, "linked as before")
        XCTAssertEqual(figure(unlinked), [nil, nil, nil])
        await HealthKitWorkoutSummarySyncService.refreshLinked(unlinked, in: ctx, now: later, source: source(sparse))
        XCTAssertEqual(figure(unlinked), [nil, nil, nil])
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: unlinked, in: ctx, source: source(sparse))
        XCTAssertEqual(figure(unlinked), [115, 107, 240])
    }

    func test_choosingTheSameWorkoutAgain_readsTheFigureAgain_andNeverLosesIt() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, sparse)
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: source(sparse.filter { $0.date <= end }))
        XCTAssertEqual(figure(s), [115, 107, 240], "nothing to read: the stored figure stays")
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx,
            source: source(sparse.map { HeartReading(date: $0.date, bpm: $0.bpm + 5, source: $0.source) }))
        XCTAssertEqual(figure(s), [120, 112, 240], "read again")
    }

    func test_choosingAnotherWorkout_dropsTheOldOnesFigure_andRemovingClearsIt() async throws {
        let ctx = try makeContext()
        let s = await synced(ctx, sparse)
        let other = workout(endingAt: end.addingTimeInterval(-20 * 3600))
        _ = try await HealthKitWorkoutSummarySyncService.link(other, to: s, in: ctx, source: source(sparse, [mine, other]))
        XCTAssertEqual(figure(s), [nil, nil, nil])
        _ = try await HealthKitWorkoutSummarySyncService.link(mine, to: s, in: ctx, source: source(sparse, [mine, other]))
        try HealthKitWorkoutSummarySyncService.removeWorkout(from: s, in: ctx)
        XCTAssertEqual(figure(s), [nil, nil, nil])
    }
}

// MARK: - What History says about recovery

@MainActor
final class RecoveryFigureDisplayTests: XCTestCase {

    private let end = Date(timeIntervalSince1970: 1_790_000_040)

    func test_theLine_saysBothValuesAndTheTimeBetweenThem() {
        let figure = RecoveryFigure(start: 115.4, later: 106.6, seconds: 140)
        XCTAssertEqual(figure.line(withDrop: false), "Recovery: 115 → 107 bpm, 2:20 after")
        XCTAssertEqual(figure.line(withDrop: true), "Recovery: 115 → 107 bpm (−8), 2:20 after")
        XCTAssertEqual(RecoveryFigure(start: 100, later: 104, seconds: 305).line(withDrop: true), "Recovery: 100 → 104 bpm, 5:05 after")
    }

    private func shows(_ points: Int, after: Double, figure: Bool) -> RecoveryDisplay {
        RecoveryDisplay.of(series: (0..<points).map(Double.init), step: 5, counted: points, workoutEnd: end,
                           now: end.addingTimeInterval(after), hasFigure: figure)
    }

    func test_aDenseSourceKeepsItsGraph_aSparseOneWithAFigureHasNone() {
        XCTAssertEqual(shows(24, after: 3600, figure: true), .graph)
        XCTAssertEqual(shows(1, after: 3600, figure: true), .nothing)
        XCTAssertEqual(shows(1, after: 3600, figure: false), .notRecorded)
    }

    func test_notRecorded_isNotSaidBeforeSevenMinutesAreOver() {
        XCTAssertEqual(shows(1, after: 419, figure: false), .nothing)
        XCTAssertEqual(shows(1, after: 420, figure: false), .notRecorded)
    }

    func test_aSessionsStoredFigure_isReadFromAllThreeValues() {
        let s = Session(date: end, status: .completed, weekIndex: 1, dayLabel: "Push", items: [])
        s.hkWorkoutEnd = end
        s.hkRecoveryStartBPM = 115; s.hkRecoveryLaterBPM = 107
        XCTAssertNil(RecoveryFigure.stored(on: s))
        XCTAssertEqual(RecoveryDisplay.of(s, now: end.addingTimeInterval(3600)), .notRecorded)
        s.hkRecoveryLaterSeconds = 140
        XCTAssertEqual(RecoveryFigure.stored(on: s), RecoveryFigure(start: 115, later: 107, seconds: 140))
        XCTAssertEqual(RecoveryDisplay.of(s, now: end.addingTimeInterval(3600)), .nothing)
    }
}
