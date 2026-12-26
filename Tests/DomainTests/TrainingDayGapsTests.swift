import XCTest
import SwiftData
@testable import ElitePerformance

/// `MesoBlock.dayGaps`: the days between a block's training days, kept through a backup.
@MainActor
final class TrainingDayGapsBackupTests: XCTestCase {

    func test_theGapsSurviveARoundTrip_andUnknownStaysUnknown() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        for (name, gaps) in [("known", [3, 1, 1, 1, 1]), ("unknown", nil)] as [(String, [Int]?)] {
            let b = MesoBlock(name: name, startDate: Date(), status: .active, totalWeeks: 6)
            b.dayGaps = gaps
            source.insert(b)
        }
        try source.save()
        let target = try BackupTestSupport.makeContainer()
        try BackupTestSupport.restore(from: source, into: target)
        let blocks = try ModelContext(target).fetch(FetchDescriptor<MesoBlock>())
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.first { $0.name == "known" }?.dayGaps, [3, 1, 1, 1, 1])
        XCTAssertNil(try XCTUnwrap(blocks.first { $0.name == "unknown" }).dayGaps)
    }

    /// A whole backup file from before the field: the key is taken out of a real export, and the file imports with everything else intact.
    func test_aBackupFromBeforeTheField_importsCleanly_withTheGapsUnknown() throws {
        let source = try BackupTestSupport.makeContainer(), ctx = ModelContext(source)
        try PopulatedStoreBuilder.build(in: ctx)
        let export = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ctx)
        defer { try? FileManager.default.removeItem(at: export.url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: export.url)) as? [String: Any])
        var blocks = try XCTUnwrap(root["mesoBlocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.filter { $0["dayGaps"] != nil }.count, 1, "precondition: a new export carries the key")
        for i in blocks.indices { blocks[i].removeValue(forKey: "dayGaps") }
        root["mesoBlocks"] = blocks
        let old = FileManager.default.temporaryDirectory.appendingPathComponent("ep_nogaps_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: old) }
        try JSONSerialization.data(withJSONObject: root).write(to: old)

        let target = try BackupTestSupport.makeContainer()
        let result = try BackupSnapshotImporter.importFullBackupJSON(from: old, modelContainer: target, applyingDeviceSideEffects: false)
        XCTAssertEqual([result.mesoBlockCount, result.sessionCount], [blocks.count, (root["sessions"] as? [Any])?.count])
        let restored = try ModelContext(target).fetch(FetchDescriptor<MesoBlock>())
        XCTAssertTrue(restored.allSatisfy { $0.dayGaps == nil })
        XCTAssertEqual(restored.first { $0.status == .active }?.scheduledDeload, true, "the other fields came across")
    }
}

// MARK: - Every way a block is created writes its gaps

@MainActor
final class TrainingDayGapsCreatorTests: SkipSessionTestCase {

    /// Fri Nov 20 2026, the first day of a Fri / Mon / Tue / Wed / Thu program.
    var friday: Date { at(11, 20) }
    let fiveDays = [2, 3, 4, 5, 6]

    func template(_ days: Int, weeks: Int = 4) -> ProgramTemplate {
        .waveless(name: "Own", totalWeeks: weeks, deloadFinalWeek: false,
                  days: (0..<days).map { WavelessDay(title: "Day \(["A", "B", "C", "D", "E", "F", "G"][$0])", slots: [.defaults(exerciseId: "bench_press", isCompound: true)]) })
    }

    func active(_ ctx: ModelContext) throws -> MesoBlock {
        try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
    }

    /// The gaps the block's own dates show, week after week (nil when they don't repeat).
    func shown(_ b: MesoBlock) -> [Int]? {
        let days = b.sessions.map { cal.startOfDay(for: $0.date) }.sorted(), n = b.sessions.filter { $0.weekIndex == 1 }.count
        let gaps = zip(days, days.dropFirst()).map { cal.dateComponents([.day], from: $0, to: $1).day! }
        let first = Array(gaps.prefix(n))
        return gaps.indices.allSatisfy { gaps[$0] == first[$0 % n] } ? first : nil
    }

    func test_changeProgram_andOnboarding_writeTheChosenDays_fromTheStartDay() throws {
        let ctx = try context()
        for (start, weekdays, expected) in [(friday, fiveDays, [3, 1, 1, 1, 1]), (at(11, 23), fiveDays, [1, 1, 1, 1, 3]), (at(11, 25), [2, 4, 6], [2, 3, 2]),
                                            (friday, [6], [7]), (friday, Array(1...7), Array(repeating: 1, count: 7))] {
            try DUPProgramReplaceService.replacePlannedProgram(startDate: start, trainingWeekdays: weekdays, context: ctx, template: template(weekdays.count), now: start)
            let b = try active(ctx)
            XCTAssertEqual(b.dayGaps, expected, "\(weekdays)")
            XCTAssertEqual(b.dayGaps, shown(b), "the block's dates agree")
        }
        try DUPProgramReplaceService.replacePlannedProgram(startDate: friday, trainingWeekdays: [1, 2, 3, 4, 6, 7], context: ctx, now: friday)
        XCTAssertEqual(try active(ctx).dayGaps, [1, 1, 1, 1, 1, 2], "a generated wave template")
    }

    func test_theWaveTemplate_scheduledAhead_writesIt() throws {
        let ctx = try context()
        try PreparedProgramSeeder.schedule(startDate: at(12, 25), deloadFirst: false, context: ctx, now: at(12, 20))
        let b = try XCTUnwrap(ScheduledBlockService.draft(in: ctx))
        XCTAssertEqual(b.dayGaps, [1, 1, 1, 1, 1, 2], "Fri to Wed, Thursday off")
        XCTAssertEqual(b.dayGaps, shown(b))
    }

    func test_startNextMeso_writesTheNewBlocksOwn() throws {
        let ctx = try context(); pin(friday)
        try DUPProgramReplaceService.replacePlannedProgram(startDate: friday, trainingWeekdays: fiveDays, context: ctx, template: template(5), now: friday)
        let old = try active(ctx)
        old.dayGaps = nil                                                            // a block from before the field: the new one reads its own dates
        let next = try SessionItemEditService.startNextMeso(SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: at(11, 30), endOldMesoNow: true, context: ctx, now: friday), in: ctx).meso
        XCTAssertEqual(next.dayGaps, [3, 1, 1, 1, 1]); XCTAssertEqual(next.dayGaps, shown(next))
        XCTAssertNil(old.dayGaps, "the old block is left as it was")
    }

    func test_maintenance_writesIt_bothWays_andLeavesItUnknownWhenTheWeekDoesNotRepeat() throws {
        let ctx = try context(); pin(friday)
        try DUPProgramReplaceService.replacePlannedProgram(startDate: friday, trainingWeekdays: fiveDays, context: ctx, template: template(5), now: friday)
        let source = try active(ctx)
        try MaintenanceProgramSeeder.seed(from: source, trainingWeekdays: fiveDays, totalWeeks: 4, startDate: at(12, 18), context: ctx)
        var b = try active(ctx)
        XCTAssertTrue(b.isMaintenance); XCTAssertEqual(b.dayGaps, [3, 1, 1, 1, 1]); XCTAssertEqual(b.dayGaps, shown(b))

        // Four weekdays for five training days (two of them shared one): the week drifts, so there is no pattern to store.
        try MaintenanceProgramSeeder.seed(from: source, trainingWeekdays: [2, 3, 4, 6], totalWeeks: 4, startDate: at(12, 18), context: ctx)
        b = try active(ctx)
        XCTAssertNil(shown(b)); XCTAssertNil(b.dayGaps)

        try MaintenanceProgramSeeder.seedFromNewProgram(template: template(4), totalWeeks: 4, startDate: at(12, 21), context: ctx)
        b = try active(ctx)
        XCTAssertEqual(b.dayGaps, [1, 2, 1, 3], "Mon, Tue, Thu, Fri"); XCTAssertEqual(b.dayGaps, shown(b))
    }

    func test_theGaps_ofWeekdaysThatMakeNoWeek_areUnknown() {
        XCTAssertNil(TrainingDayGaps.gaps(weekdays: []))
        XCTAssertNil(TrainingDayGaps.gaps(weekdays: [2, 3, 2]), "one weekday twice")
        XCTAssertNil(TrainingDayGaps.gaps(weekdays: [2, 5, 3, 4]), "comes round twice")
        XCTAssertEqual(TrainingDayGaps.gaps(weekdays: [6, 2, 3, 4, 5]), [3, 1, 1, 1, 1])
        // Five weekdays for four training days a week: Mon to Thu looks like a week of its own, but the next one starts on Friday.
        XCTAssertNil(TrainingDayGaps.gaps(dates: [23, 24, 25, 26, 27, 30].map { at(11, $0) }, daysPerWeek: 4, calendar: cal))
    }
}

// MARK: - The launch fills in blocks from before the field

@MainActor
final class TrainingDayGapsBackfillTests: SkipSessionTestCase {
    let fri = [0, 3, 4, 5, 6]                                                         // Fri, Mon, Tue, Wed, Thu from a Friday start

    override func setUp() async throws {
        try await super.setUp()
        // Every completion flag is put back afterwards; a test starts as after a restore.
        let saved = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasSuffix(".completed") }
        clearFlags()
        addTeardownBlock { @MainActor in
            self.clearFlags()
            for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) }
        }
    }

    func clearFlags() {
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// A block starting Fri Nov 20 2026: `weeks` holds each week's days, counted from that week's Friday.
    @discardableResult
    func program(_ ctx: ModelContext, _ name: String, _ weeks: [[Int]], status: MesoStatus = .active) -> MesoBlock {
        let b = MesoBlock(name: name, startDate: at(11, 20), status: status, totalWeeks: weeks.count)
        ctx.insert(b)
        var index = 0
        for (w, days) in weeks.enumerated() {
            for (n, d) in days.enumerated() {
                index += 1
                let s = session(ctx, b, cal.date(byAdding: .day, value: 7 * w + d, to: at(11, 20))!, week: w + 1, label: "Day \(n)", item())
                s.programIndex = index
            }
        }
        return b
    }

    func test_itFillsActiveAndScheduledBlocks_andNothingElse() throws {
        let ctx = try context()
        // Two pushes: week 1's first day a day late, week 2's last three a day late.
        let active = program(ctx, "active", [[1, 3, 4, 5, 6], [0, 3, 5, 6, 7], fri, fri])
        let draft = program(ctx, "draft", [fri, fri], status: .draft), archived = program(ctx, "archived", [fri, fri], status: .archived)
        let known = program(ctx, "known", [fri, fri]); known.dayGaps = [7]
        // What isn't the program: an added session every week, and (in a block of its own) deload weeks put in on other days.
        for w in 0..<4 { session(ctx, active, at(11, 22 + 7 * w), week: w + 1, label: "Athletic", item()) }
        let deloads = program(ctx, "deloads", [fri, fri, [1, 2, 3, 4, 5], [1, 2, 3, 4, 5]])
        for s in deloads.sessions where s.weekIndex > 2 { s.insertedDeload = true }
        try ctx.save()
        let stamp = active.updatedAt, dates = try ctx.fetch(FetchDescriptor<Session>()).map(\.date)
        TrainingDayGapsBackfill.runIfNeeded(in: ctx)
        XCTAssertEqual(active.dayGaps, [3, 1, 1, 1, 1]); XCTAssertEqual(draft.dayGaps, [3, 1, 1, 1, 1])
        XCTAssertNil(archived.dayGaps); XCTAssertEqual(known.dayGaps, [7], "a stored pattern is kept")
        XCTAssertEqual(active.updatedAt, stamp); XCTAssertEqual(try ctx.fetch(FetchDescriptor<Session>()).map(\.date), dates)
        XCTAssertEqual(deloads.dayGaps, [3, 1, 1, 1, 1]); XCTAssertFalse(ctx.hasChanges)
    }

    func test_anUnclearBlock_staysEmpty() throws {
        let ctx = try context()
        func why(_ weeks: [[Int]]) -> TrainingDayGapsBackfill.Unclear? {
            if case .failure(let w) = TrainingDayGapsBackfill.recover(program(ctx, "x", weeks)) { return w }
            return nil
        }
        XCTAssertNil(why([fri, fri, fri]), "precondition: a clear one")
        XCTAssertEqual(why([]), .tooFewWeeks); XCTAssertEqual(why([fri]), .tooFewWeeks)
        XCTAssertEqual(why([[0, 3], [1, 3]]), .noCommonWeekday)
        XCTAssertEqual(why([[0, 3, 4], [0, 3, 7], [0, 3, 7]]), .sharedWeekday, "the third day is pushed to Friday, the first day's weekday")
        XCTAssertEqual(why([[0, 5, 3], [0, 5, 3]]), .notOneWeek)
        XCTAssertEqual(why([[0, 3, 5], [0, 4, 4], [1, 3, 4], [0, 3, 4]]), .noWholeWeeks, "each day has a favourite, but only one week follows all three")
        let shared = program(ctx, "shared", [[0, 3, 4], [0, 3, 7], [0, 3, 7]])
        TrainingDayGapsBackfill.runIfNeeded(in: ctx)
        XCTAssertNil(shared.dayGaps)
    }

    func test_itRunsOnce_andWaitsForSessions() throws {
        let ctx = try context()
        TrainingDayGapsBackfill.runIfNeeded(in: ctx)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: TrainingDayGapsBackfill.completionKey), "an empty store: still to do, after a restore")
        let b = program(ctx, "b", [fri, fri]); try ctx.save()
        TrainingDayGapsBackfill.runIfNeeded(in: ctx)
        XCTAssertEqual(b.dayGaps, [3, 1, 1, 1, 1]); XCTAssertTrue(UserDefaults.standard.bool(forKey: TrainingDayGapsBackfill.completionKey))
        let later = program(ctx, "later", [fri, fri]); try ctx.save()
        TrainingDayGapsBackfill.runIfNeeded(in: ctx)
        XCTAssertNil(later.dayGaps, "once")
    }

    /// The real Dec 25 backups through a whole launch: the active block gets its pattern, nothing else in the export changes, and a second
    /// launch changes nothing at all.
    func test_realBackups_getTheirPattern_andTheLaunchChangesNothingElse() throws {
        let downloads = NSHomeDirectory().components(separatedBy: "/Library").first! + "/Downloads/"
        let files = [("ElitePerformance_Backup_v1_2026-12-25_15-40-28.json", [3, 1, 1, 1, 1]), ("ElitePerformance_Backup_v1_2026-12-25_15-00-54.json", [1, 1, 1, 1, 1, 2])]
            .filter { FileManager.default.fileExists(atPath: downloads + $0.0) }
        try XCTSkipIf(files.isEmpty, "no Dec 25 backups in Downloads")
        for (file, expected) in files {
            clearFlags()
            if let at = FixtureClock.exportedAt(downloads + file) { pin(at) }
            _ = try context()
            let container = keep.last!
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: downloads + file), modelContainer: container)
            let before = try exported(container)
            StartupBackfills.run(using: container)
            var after = try exported(container)
            let active = try XCTUnwrap(try ModelContext(container).fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active })
            XCTAssertEqual(active.dayGaps, expected, file)

            let once = after
            var blocks = try XCTUnwrap(after["mesoBlocks"] as? [[String: Any]])
            XCTAssertEqual(blocks.compactMap { $0["dayGaps"] as? [Int] }, [expected], "\(file): the active block only")
            for i in blocks.indices { blocks[i].removeValue(forKey: "dayGaps") }
            after["mesoBlocks"] = blocks
            after["sessions"] = try withoutFixedLoadFills(after, before, container)
            XCTAssertEqual(after as NSDictionary, before as NSDictionary, "\(file): the new field is the only change")
            StartupBackfills.run(using: container)
            XCTAssertEqual(try exported(container) as NSDictionary, once as NSDictionary, "\(file): a second launch changes nothing")
        }
    }

    /// A launch also fills a fixed-load lift's blank planned load (its own tests cover that): those rows are set back before comparing.
    private func withoutFixedLoadFills(_ after: [String: Any], _ before: [String: Any], _ container: ModelContainer) throws -> [[String: Any]] {
        let exempt = Set(try ModelContext(container).fetch(FetchDescriptor<UserProfile>()).first?.exemptExerciseIds ?? [])
        func items(_ export: [String: Any]) -> [[String: Any]] {
            (export["sessions"] as? [[String: Any]] ?? []).flatMap { $0["items"] as? [[String: Any]] ?? [] }
        }
        let old = Dictionary(uniqueKeysWithValues: items(before).compactMap { i in (i["id"] as? String).map { ($0, i) } })
        return try XCTUnwrap(after["sessions"] as? [[String: Any]]).map { session in
            var session = session
            session["items"] = (session["items"] as? [[String: Any]] ?? []).map { item -> [String: Any] in
                guard let id = item["id"] as? String, let was = old[id], exempt.contains(item["exerciseId"] as? String ?? ""),
                      (was["plannedLoadsBySet"] as? [Double] ?? []).allSatisfy({ $0 == 0 }), (was["suggestedLoad"] as? Double ?? 0) == 0
                else { return item }
                return was
            }
            return session
        }
    }

    /// The export without the lines that name the export itself.
    func exported(_ container: ModelContainer) throws -> [String: Any] {
        let r = try BackupSnapshotExporter.exportFullBackupJSON(modelContext: ModelContext(container))
        defer { try? FileManager.default.removeItem(at: r.url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: r.url)) as? [String: Any])
        for k in ["exportedAt", "metadata"] { root.removeValue(forKey: k) }
        return root
    }
}
