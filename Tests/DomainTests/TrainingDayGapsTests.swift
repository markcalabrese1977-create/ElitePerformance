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
