import XCTest
import SwiftData
@testable import ElitePerformance

/// `MesoBlock.scheduleStyle`: Fixed days (the default, and what an empty value means) or Flexible.
@MainActor
final class ScheduleStyleBackupTests: XCTestCase {

    func test_anUnsetOrEmptyValue_meansFixedDays() {
        let b = MesoBlock(name: "B", startDate: Date())
        XCTAssertNil(b.scheduleStyle); XCTAssertEqual(b.style, .fixed)
        for (raw, style) in [("", .fixed), ("fixed", .fixed), ("flexible", .flexible), ("something-newer", .fixed)] as [(String, ScheduleStyle)] {
            b.scheduleStyle = raw
            XCTAssertEqual(b.style, style, raw)
        }
    }

    func test_theStyleSurvivesARoundTrip_andAnOldBackupImportsAsFixed() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        for (name, raw) in [("unset", nil), ("flexible", "flexible"), ("newer", "something-newer")] as [(String, String?)] {
            let b = MesoBlock(name: name, startDate: Date(), status: .active)
            b.scheduleStyle = raw
            source.insert(b)
        }
        try source.save()
        let url = try BackupTestSupport.exportFile(source)
        defer { try? FileManager.default.removeItem(at: url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var blocks = try XCTUnwrap(root["mesoBlocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["scheduleStyle"] as? String }.sorted(), ["flexible", "something-newer"], "an unset style writes no key")

        func restored(_ file: URL) throws -> [String: String?] {
            let c = try BackupTestSupport.makeContainer()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: file, modelContainer: c, applyingDeviceSideEffects: false)
            return Dictionary(uniqueKeysWithValues: try ModelContext(c).fetch(FetchDescriptor<MesoBlock>()).map { ($0.name, $0.scheduleStyle) })
        }
        XCTAssertEqual(try restored(url), ["unset": nil, "flexible": "flexible", "newer": "something-newer"])

        for i in blocks.indices { blocks[i].removeValue(forKey: "scheduleStyle") }
        root["mesoBlocks"] = blocks
        let old = FileManager.default.temporaryDirectory.appendingPathComponent("ep_nostyle_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: old) }
        try JSONSerialization.data(withJSONObject: root).write(to: old)
        XCTAssertEqual(try restored(old), ["unset": nil, "flexible": nil, "newer": nil])
    }
}

@MainActor
final class ScheduleStyleNextMesoTests: SkipSessionTestCase {

    func test_startNextMeso_copiesTheStyle() throws {
        for raw in [nil, "flexible"] as [String?] {
            let ctx = try context()
            let old = block(ctx, start: at(9, 7)); old.scheduleStyle = raw
            let s = session(ctx, old, at(9, 7, 18), label: "Upper", item(), status: .completed)
            s.programIndex = 1; done(s.items[0], reps: 8)
            try ctx.save()
            let plan = SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: at(9, 21), endOldMesoNow: true, context: ctx, now: at(9, 20, 9))
            XCTAssertEqual(plan.refusals, [])
            _ = try SessionItemEditService.startNextMeso(plan, in: ctx)
            let next = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Next" })
            XCTAssertEqual(next.scheduleStyle, raw)
        }
    }
}

// MARK: - The "still ahead" rule and its readers

/// Upper A on Dec 7 (done, 110 lb), then unstarted on Dec 14, 21 and 28, seen on Tue Dec 22. Dec 14 has no load yet.
@MainActor
class StillAheadTestCase: SkipSessionTestCase {
    var now: Date { at(12, 22, 9) }

    struct Block { let ctx: ModelContext; let meso: MesoBlock; let done, first, second, next: Session }

    func make(_ style: ScheduleStyle, wave: String? = nil) throws -> Block {
        let ctx = try context()
        let b = block(ctx, start: at(12, 7)); b.scheduleStyle = style.rawValue
        func add(_ day: Int, week: Int, index: Int, load: Double = 100, status: SessionStatus = .planned) -> Session {
            let s = session(ctx, b, at(12, day, 12), week: week, item(load, wave: wave), status: status)
            s.programIndex = index
            return s
        }
        let done = add(7, week: 1, index: 1, load: 110, status: .completed); self.done(done.items[0], reps: 8, load: 110)
        done.completedAt = done.date
        let first = add(14, week: 2, index: 2, load: 0), second = add(21, week: 3, index: 3), next = add(28, week: 4, index: 4)
        try ctx.save()
        pin(now)
        return Block(ctx: ctx, meso: b, done: done, first: first, second: second, next: next)
    }

    /// A session the lifter added (no program index), past-dated and unstarted.
    func added(_ b: Block, day: Int = 15, load: Double = 100) throws -> Session {
        let s = session(b.ctx, b.meso, at(12, day, 12), week: 2, item(load))
        try b.ctx.save()
        return s
    }
}

@MainActor
final class StillAheadRuleTests: StillAheadTestCase {

    func test_flexible_keepsAnUnstartedProgramSessionAhead_whateverItsDate() throws {
        let fixed = try make(.fixed), flexible = try make(.flexible)
        XCTAssertFalse(StillAhead.holds(fixed.first, byDate: false))
        XCTAssertTrue(StillAhead.holds(flexible.first, byDate: false))
        XCTAssertTrue(StillAhead.holds(fixed.first, byDate: true), "Fixed days is the reader's own answer")
    }

    func test_skippedStartedDoneAndAddedSessions_areTheSameInBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now
            b.second.items[0].actualReps = [8, 0, 0]                    // a set logged: started
            let extra = try added(b)
            for s in [b.done, b.first, b.second, extra] {
                XCTAssertFalse(StillAhead.holds(s, byDate: false), "\(style) \(s.date)")
                XCTAssertTrue(StillAhead.holds(s, byDate: true), "\(style) \(s.date)")
            }
        }
    }
}

@MainActor
final class StillAheadRefreshTests: StillAheadTestCase {

    /// The loads the launch pass would write, by session date.
    private func writes(_ b: Block) throws -> [String: Double] {
        let changes = PlaceholderRefresh.plan(in: b.ctx, now: now).filter { !$0.noteOnly }
        return Dictionary(uniqueKeysWithValues: changes.map { ("\(cal.component(.day, from: $0.session.date))", $0.newLoad) })
    }

    func test_whichSessionsAreFilled_andWhatCountsAsMissed() throws {
        // Fixed days: Dec 21 is behind today, so Dec 28 is filled for the missed session; Dec 14 is left as it is.
        XCTAssertEqual(try writes(make(.fixed)), ["28": 110])
        // Flexible: Dec 14 is still ahead and gets its held load; nothing was missed, so Dec 21 and 28 are not rewritten.
        XCTAssertEqual(try writes(make(.flexible)), ["14": 110])
    }

    func test_aSkippedPredecessor_isMissedInBothStyles_andASkippedOrAddedPastSessionIsNotFilled() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now
            b.second.skippedAt = now
            _ = try added(b, load: 0)
            XCTAssertEqual(try writes(b), ["28": 110], "\(style)")
        }
    }

    func test_aPastDatedDeloadWeek_isSizedOnlyWhenFlexible() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.items[0].waveRaw = "deload"
            let sized = PlaceholderRefresh.plan(in: b.ctx, now: now).filter { if case .scheduledDeload = $0.reason { return true }; return false }
            XCTAssertEqual(sized.map { $0.session === b.first }, style == .flexible ? [true] : [], "\(style)")
        }
    }
}
