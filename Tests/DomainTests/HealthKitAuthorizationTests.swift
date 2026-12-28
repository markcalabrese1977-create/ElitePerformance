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
    func basalSamples(from start: Date, to end: Date) async throws -> [BasalEnergy.Sample] {
        calls.append("basal")
        return basal ?? [BasalEnergy.Sample(source: "watch", start: start, end: end, kilocalories: 120)]
    }
    func heartRateStats(from start: Date, to end: Date) async throws -> (avg: Double, max: Double) {
        calls.append("stats")
        if statsFail { throw Boom() }
        return (130, 150)
    }
    func workout(id: UUID) async throws -> HKWorkout? { calls.append("byID"); return workouts.first { $0.uuid == id } }
    var statsFail = false
    func heartRateSamples(from start: Date, to end: Date) async throws -> [HKQuantitySample] {
        calls.append("samples")
        return samples.filter { $0.startDate >= start && $0.startDate <= end }
    }
    func restingHeartRateAverage(endingAt end: Date, lookbackDays: Int) async throws -> Double? { calls.append("rhr"); return restingHR }
    func dateOfBirthComponents() throws -> DateComponents {
        calls.append("dob")
        guard let birth else { throw Boom() }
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
        await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: ctx, source: source)
        await HealthKitWorkoutSummarySyncService.syncForCompletedSession(s, in: ctx, source: source)   // a second Complete
        XCTAssertEqual(everything(), before)
        XCTAssertEqual(source.calls, [], "Health is not asked")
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
    private var cutOff: [HKQuantitySample] { [-2400.0, -1800, -1200, -600, -60].map { beat($0, 140) } }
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
        await refresh(ctx, at: 7200, later)
        XCTAssertEqual(s.hkPostWorkoutHeartRateBPM.last, 100, "a complete series is final")
        XCTAssertEqual(later.calls, [], "Health is not asked again")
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

        let after = stored(s), later = source(toTheEnd + [beat(5, 77), beat(116, 66)])
        await refresh(ctx, at: 7200, later)
        XCTAssertEqual(stored(s), after)
        XCTAssertEqual(later.calls, [])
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
