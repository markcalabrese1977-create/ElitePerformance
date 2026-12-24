import XCTest
import SwiftData
@testable import ElitePerformance

/// Restore must leave derived and mirrored state consistent with what was restored.
final class BackupRestoreRecordsTests: XCTestCase {

    private var sandbox: DefaultsSandbox!

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    private let early = BackupTestSupport.date(1_000_000)
    private let late = BackupTestSupport.date(2_000_000)

    /// bench: 200x5 (1000) early, then 150x5 (750) late; row: 100x10 (1000) late; one planned session is ignored.
    private func seedSource() throws -> ModelContext {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        let s1 = Session(date: early, status: .completed, weekIndex: 1, dayLabel: "A", items: [
            BackupTestSupport.item(1, "bench_press", name: "Bench Press", reps: [5, 4], loads: [200, 190])
        ])
        let s2 = Session(date: late, status: .completed, weekIndex: 2, dayLabel: "A", items: [
            BackupTestSupport.item(1, "bench_press", name: "Bench Press", reps: [5], loads: [150]),
            BackupTestSupport.item(2, "barbell_row", name: "Barbell Row", reps: [10], loads: [100])
        ])
        let planned = Session(date: BackupTestSupport.date(3_000_000), status: .planned, weekIndex: 3, dayLabel: "A", items: [
            BackupTestSupport.item(1, "bench_press", name: "Bench Press", reps: [5], loads: [500])
        ])
        [s1, s2, planned].forEach(ctx.insert)
        try ctx.save()
        return ctx
    }

    func test_restore_leavesRecordsDerivable_fromCompletedSessions_withSessionDates() throws {
        let source = try seedSource()
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)

        let ctx = ModelContext(target)
        let sessions = try ctx.fetch(FetchDescriptor<Session>())
        let bests = PersonalRecords.bests(from: SetRecordBuilder.build(sessions: sessions).sets)
        XCTAssertEqual(Set(bests.keys), ["bench_press", "barbell_row"])
        XCTAssertEqual(bests["bench_press"]?.load, 200)
        XCTAssertEqual(bests["bench_press"]?.reps, 5)
        XCTAssertEqual(bests["bench_press"]?.date, early, "the date of the session that set the record")
        XCTAssertEqual(bests["barbell_row"]?.date, late)
    }

    func test_firstLiftAfterRestore_isNotAFalsePR() throws {
        let source = try seedSource()
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)
        let ctx = ModelContext(target)

        func newSession(_ d: Int, load: Double) -> SessionItem {
            let it = BackupTestSupport.item(1, "bench_press", name: "Bench Press", reps: [5], loads: [load])
            let s = Session(date: late.addingTimeInterval(Double(d) * 86_400), status: .completed, weekIndex: 1, dayLabel: "D", items: [it])
            ctx.insert(s)
            return it
        }
        let lighter = newSession(1, load: 180)
        let heavier = newSession(2, load: 210)
        try ctx.save()
        let sessions = try ctx.fetch(FetchDescriptor<Session>())
        let records = SetRecordBuilder.build(sessions: sessions)
        let flagged = PRRebuildService.recordItems(sessions: sessions, records: records)
        XCTAssertFalse(flagged.contains(lighter.persistentModelID), "180x5 does not beat the restored 200x5")
        XCTAssertTrue(flagged.contains(heavier.persistentModelID))
    }
}

// MARK: - Custom-exercise UserDefaults mirror

final class BackupRestoreCustomMirrorTests: XCTestCase {

    private var sandbox: DefaultsSandbox!
    let mirrorKey = "custom_exercises_v2"

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
        UserDefaults.standard.removeObject(forKey: mirrorKey)
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    func mirror() throws -> [CatalogExercise] {
        guard let data = UserDefaults.standard.data(forKey: mirrorKey) else { return [] }
        return try JSONDecoder().decode([CatalogExercise].self, from: data)
    }

    func test_restore_rebuildsMirrorWithEveryField_includingIsBodyweight() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        let pull = ExerciseCatalog.addCustomExercise(name: "Rope Climb Probe", primaryMuscle: .back,
                                                     isCompound: true, isBodyweight: true, in: source)
        let curl = ExerciseCatalog.addCustomExercise(name: "Wrist Roller Probe", primaryMuscle: .biceps,
                                                     isCompound: false, isBodyweight: false, in: source)
        let expected = Set([pull, curl])

        // A fresh install: SwiftData is restored from the file, the UserDefaults mirror starts empty.
        UserDefaults.standard.removeObject(forKey: mirrorKey)
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)

        XCTAssertEqual(Set(try mirror()), expected, "every CatalogExercise field survives, not just id/name/muscle/compound")
        XCTAssertTrue(ExerciseCatalog.isBodyweight(exerciseId: pull.id), "a restored bodyweight custom is still bodyweight")
        XCTAssertFalse(ExerciseCatalog.isBodyweight(exerciseId: curl.id))
    }
}

extension BackupRestoreCustomMirrorTests {
    func test_restoreOfBackupWithNoCustoms_clearsAStaleMirror() throws {
        let stale = [CatalogExercise(id: "stale_probe_id", name: "Stale Probe", primaryMuscle: .chest, isCompound: false)]
        UserDefaults.standard.set(try JSONEncoder().encode(stale), forKey: mirrorKey)
        XCTAssertEqual(try mirror().count, 1, "precondition: a stale entry is mirrored")

        let source = ModelContext(try BackupTestSupport.makeContainer())
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)

        XCTAssertTrue(try mirror().isEmpty, "the mirror follows the restored SwiftData, which has no customs")
        XCTAssertFalse(ExerciseCatalog.all.contains { $0.id == "stale_probe_id" })
    }
}

// MARK: - Legacy exerciseNotes.v1.<id> keys

final class LegacyExerciseNotesBackfillTests: XCTestCase {

    private var sandbox: DefaultsSandbox!
    private let ids = ["bench_press", "plank", "barbell_row", "hammer_curl"]

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
        ids.forEach { ExerciseNotesStore.clear(exerciseId: $0) }
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    private func notes(_ ctx: ModelContext) throws -> [String: String] {
        Dictionary(uniqueKeysWithValues: try ctx.fetch(FetchDescriptor<ExerciseNote>()).map { ($0.exerciseId, $0.note) })
    }

    func test_movesEveryLegacyKey_intoExerciseNote_andTheExportIncludesThem() throws {
        ExerciseNotesStore.save(exerciseId: "bench_press", note: "  pause the first rep  ")
        ExerciseNotesStore.save(exerciseId: "plank", note: "squeeze glutes")
        let ctx = ModelContext(try BackupTestSupport.makeContainer())

        LegacyExerciseNotesBackfill.runIfNeeded(in: ctx)

        XCTAssertEqual(try notes(ctx), ["bench_press": "pause the first rep", "plank": "squeeze glutes"])
        XCTAssertTrue(ExerciseNotesStore.legacyEntries().isEmpty, "legacy keys are deleted once the save succeeded")
        let exported = try XCTUnwrap(BackupTestSupport.exportJSON(ctx)["exerciseNotes"] as? [[String: Any]])
        XCTAssertEqual(Set(exported.compactMap { $0["exerciseId"] as? String }), ["bench_press", "plank"])

        // Idempotent: a second run adds nothing.
        LegacyExerciseNotesBackfill.runIfNeeded(in: ctx)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<ExerciseNote>()).count, 2)
    }

    func test_neverOverwritesAnExistingNote_andKeepsItsLegacyKey() throws {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        ctx.insert(ExerciseNote(exerciseId: "barbell_row", note: "newer note in SwiftData"))
        try ctx.save()
        ExerciseNotesStore.save(exerciseId: "barbell_row", note: "older legacy text")
        ExerciseNotesStore.save(exerciseId: "hammer_curl", note: "neutral grip")

        LegacyExerciseNotesBackfill.runIfNeeded(in: ctx)

        XCTAssertEqual(try notes(ctx), ["barbell_row": "newer note in SwiftData", "hammer_curl": "neutral grip"])
        XCTAssertEqual(ExerciseNotesStore.legacyEntries().map(\.exerciseId), ["barbell_row"],
                       "the conflicting legacy text is not discarded")
    }

    func test_blankLegacyKeys_createNoNote_andAreRemoved() throws {
        ExerciseNotesStore.save(exerciseId: "plank", note: "   \n ")
        let ctx = ModelContext(try BackupTestSupport.makeContainer())

        LegacyExerciseNotesBackfill.runIfNeeded(in: ctx)

        XCTAssertTrue(try notes(ctx).isEmpty)
        XCTAssertTrue(ExerciseNotesStore.legacyEntries().isEmpty)
    }
}

// MARK: - App Group mechanicalLoad.* projection

final class BackupRestoreMechanicalLoadTests: XCTestCase {

    private var sandbox: DefaultsSandbox!

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    func test_restore_rebuildsTheAppGroupProjection() throws {
        guard let group = UserDefaults(suiteName: MechanicalLoadSharedStore.appGroupID) else {
            throw XCTSkip("App Group defaults unavailable in this environment")
        }
        let day = BackupTestSupport.date(1_000_000)
        let source = ModelContext(try BackupTestSupport.makeContainer())
        source.insert(SessionHistory(date: day, weekIndex: 1, title: "A", subtitle: "Week 1", totalExercises: 1,
                                     totalSets: 3, totalVolume: 100, mechanicalLoad: 4321, exercises: []))
        try source.save()

        // Left behind by whatever was on the device before: a day the restored history does not have.
        let staleKey = MechanicalLoadSharedStore.keyPrefix + "1900-01-01"
        group.set(777.0, forKey: staleKey)
        group.removeObject(forKey: MechanicalLoadSharedStore.keyPrefix + Self.dateKey(day))
        XCTAssertEqual(group.double(forKey: staleKey), 777, "precondition: the group store is writable here")

        try BackupTestSupport.restore(from: source, into: try BackupTestSupport.makeContainer())

        XCTAssertEqual(MechanicalLoadSharedStore.read(for: day), 4321, "the restored day is projected")
        XCTAssertEqual(group.double(forKey: staleKey), 0, "a projection with no history behind it is cleared")
    }

    private static func dateKey(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Calendar.current.startOfDay(for: date))
    }
}

// MARK: - warmup.isHidden.v1 (user preference, backed up through AppState)

final class BackupWarmupPreferenceTests: XCTestCase {

    private var sandbox: DefaultsSandbox!
    private let key = AppStateBridge.warmupHiddenKey

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        sandbox.restore()
        super.tearDown()
    }

    func test_setWarmupHidden_isExported() throws {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        AppStateBridge.setWarmupHidden(true, in: ctx)

        let appState = try XCTUnwrap(BackupTestSupport.exportJSON(ctx)["appState"] as? [String: Any])
        XCTAssertEqual(appState["warmupHidden"] as? Bool, true)
    }

    func test_restore_putsThePreferenceBackInUserDefaults() throws {
        for hidden in [true, false] {
            let source = ModelContext(try BackupTestSupport.makeContainer())
            AppStateBridge.setWarmupHidden(hidden, in: source)
            UserDefaults.standard.set(!hidden, forKey: key)   // the device disagrees with the backup

            let target = try BackupTestSupport.makeContainer()
            try BackupTestSupport.restore(from: source, into: target)

            XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, hidden, "restored value wins (\(hidden))")
            XCTAssertEqual(try ModelContext(target).fetch(FetchDescriptor<AppState>()).first?.warmupHidden, hidden)
        }
    }

    func test_backupWithoutThePreference_leavesTheDevicesOwnSetting() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        source.insert(AppState())
        try source.save()
        UserDefaults.standard.set(true, forKey: key)

        try BackupTestSupport.restore(from: source, into: try BackupTestSupport.makeContainer())

        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Bool, true, "a nil backup value never clears it")
    }

    func test_existingDeviceSetting_isCapturedIntoAppState() throws {
        UserDefaults.standard.set(true, forKey: key)
        let ctx = ModelContext(try BackupTestSupport.makeContainer())

        AppStateBridge.importFromUserDefaultsIfNeeded(in: ctx)

        XCTAssertEqual(AppStateBridge.shared(in: ctx).warmupHidden, true)
    }
}

// MARK: - Effort mode after a restore

@MainActor
final class BackupRestoreEffortModeTests: XCTestCase {

    private var sandbox: DefaultsSandbox!
    private var directory: URL!

    override func setUp() {
        super.setUp()
        sandbox = DefaultsSandbox()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("effort-\(UUID().uuidString)")
    }

    override func tearDown() {
        sandbox.restore()
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// A backup whose profile holds `mode`, with one completed compound set logged at 1 RIR.
    private func backup(_ mode: EffortMode) throws -> URL {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        let profile = UserProfile()
        profile.effortModeRaw = mode.rawValue
        ctx.insert(profile)
        let item = BackupTestSupport.item(1, "bench_press", name: "Bench Press", reps: [8], loads: [200])
        item.actualRIRs = [1]
        ctx.insert(Session(date: BackupTestSupport.date(1_780_000_000), status: .completed, weekIndex: 1, items: [item]))
        try ctx.save()
        return try BackupTestSupport.exportFile(ctx)
    }

    /// Restores as Settings does, with no relaunch, and checks every way the app reads the mode.
    private func assertRestoreShows(_ mode: EffortMode, into phone: ModelContainer, line: UInt = #line) throws {
        let file = try backup(mode)
        defer { try? FileManager.default.removeItem(at: file) }
        try BackupRestoreCoordinator.restore(from: file, container: phone, snapshotDirectory: directory)

        let ctx = ModelContext(phone)
        let profile = try XCTUnwrap(ctx.fetch(FetchDescriptor<UserProfile>()).first)
        XCTAssertEqual(profile.effortModeRaw, mode.rawValue, "the profile", line: line)
        XCTAssertEqual(EffortTracking.resolved(profile: profile, in: ctx), mode, "the Settings picker", line: line)
        XCTAssertEqual(EffortTracking.mode, mode, "coaching and text", line: line)
        XCTAssertEqual(UserDefaults.standard.string(forKey: EffortTracking.mirrorKey), mode.rawValue, "the screens' @AppStorage", line: line)
        let item = try XCTUnwrap(ctx.fetch(FetchDescriptor<SessionItem>()).first)
        XCTAssertEqual(RIREntry.decisionRIR(item, at: 0), mode == .off ? nil : 1, "the RIR progression reads", line: line)
    }

    func test_detailedPhone_simpleBackup_readsSimpleWithoutARelaunch() throws {
        EffortTracking.mode = .detailed
        try assertRestoreShows(.simple, into: try BackupTestSupport.makeContainer())
    }

    func test_freshInstall_detailedBackup_readsDetailedWithoutARelaunch() throws {
        EffortTracking.clearMirror()
        let phone = try BackupTestSupport.makeContainer()
        StartupBackfills.run(using: phone)
        XCTAssertEqual(EffortTracking.mode, .simple, "a first launch with no data is Simple")
        try assertRestoreShows(.detailed, into: phone)
    }

    func test_effortOffPhone_detailedBackup_readsDetailedWithoutARelaunch() throws {
        EffortTracking.mode = .off
        try assertRestoreShows(.detailed, into: try BackupTestSupport.makeContainer())
    }
}
