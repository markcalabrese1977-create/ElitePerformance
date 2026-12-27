import XCTest
import SwiftData
import SwiftUI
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

// MARK: - "No same body half on back-to-back days": the stored switch

/// `MesoBlock.noBackToBackHalves`: nil is off.
@MainActor
final class BackToBackSwitchBackupTests: XCTestCase {

    func test_theSwitchSurvivesARoundTrip_andAnOldBackupImportsAsOff() throws {
        let source = ModelContext(try BackupTestSupport.makeContainer())
        let off = MesoBlock(name: "off", startDate: Date(), status: .active), on = MesoBlock(name: "on", startDate: Date(), status: .active)
        XCTAssertNil(off.noBackToBackHalves); XCTAssertFalse(off.keepsHalvesApart)
        on.noBackToBackHalves = true
        source.insert(off); source.insert(on); try source.save()
        let url = try BackupTestSupport.exportFile(source)
        defer { try? FileManager.default.removeItem(at: url) }
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var blocks = try XCTUnwrap(root["mesoBlocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.compactMap { $0["noBackToBackHalves"] as? Bool }, [true], "an unset switch writes no key")

        func restored(_ file: URL) throws -> [String: Bool?] {
            let c = try BackupTestSupport.makeContainer()
            _ = try BackupSnapshotImporter.importFullBackupJSON(from: file, modelContainer: c, applyingDeviceSideEffects: false)
            return Dictionary(uniqueKeysWithValues: try ModelContext(c).fetch(FetchDescriptor<MesoBlock>()).map { ($0.name, $0.noBackToBackHalves) })
        }
        XCTAssertEqual(try restored(url), ["off": nil, "on": true])

        for i in blocks.indices { blocks[i].removeValue(forKey: "noBackToBackHalves") }
        root["mesoBlocks"] = blocks
        let old = FileManager.default.temporaryDirectory.appendingPathComponent("ep_noswitch_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: old) }
        try JSONSerialization.data(withJSONObject: root).write(to: old)
        XCTAssertEqual(try restored(old), ["off": nil, "on": nil])
    }
}

@MainActor
final class BackToBackSwitchScreenTests: BlockRescheduleTestCase {

    func test_startNextMeso_copiesTheSwitch() throws {
        for value in [nil, true] as [Bool?] {
            let ctx = try context()
            let old = block(ctx, start: at(9, 7)); old.noBackToBackHalves = value
            let s = session(ctx, old, at(9, 7, 18), label: "Upper", item(), status: .completed)
            s.programIndex = 1; done(s.items[0], reps: 8)
            try ctx.save()
            let plan = SessionItemEditService.planNextMeso(meso: old, name: "Next", startDate: at(9, 21), endOldMesoNow: true, context: ctx, now: at(9, 20, 9))
            XCTAssertEqual(plan.refusals, [])
            _ = try SessionItemEditService.startNextMeso(plan, in: ctx)
            let next = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.name == "Next" })
            XCTAssertEqual(next.noBackToBackHalves, value)
        }
    }

    func test_changingOnlyTheSwitch_canBeConfirmed_andMovesNothing() throws {
        let ctx = try context(); let (b, s) = program(ctx); try ctx.save()
        let now = at(12, 11, 9), before = days(s)
        XCTAssertFalse(BlockReschedule.planRestore(b, keepsHalvesApart: false, context: ctx, now: now).isApplicable, "off is what it is already")
        let on = BlockReschedule.planRestore(b, keepsHalvesApart: true, context: ctx, now: now)
        XCTAssertTrue(on.isApplicable); XCTAssertEqual(on.keepsHalvesApart, true)
        XCTAssertEqual(RestoreRestDaysText.confirmTitle(on), "Back up and save the switch")
        XCTAssertNil(b.noBackToBackHalves, "a preview writes nothing")
        XCTAssertEqual(try BlockReschedule.apply(on, in: ctx), 0)
        XCTAssertEqual(b.noBackToBackHalves, true); XCTAssertEqual(days(s), before)

        let off = BlockReschedule.planRestore(b, keepsHalvesApart: false, context: ctx, now: now)
        _ = try BlockReschedule.apply(off, in: ctx)
        XCTAssertNil(b.noBackToBackHalves, "off is stored as empty")
    }

    func test_aFailedSave_putsTheSwitchBack() throws {
        let ctx = try context(); let (b, _) = program(ctx); try ctx.save()
        let p = BlockReschedule.planRestore(b, keepsHalvesApart: true, context: ctx, now: at(12, 11, 9))
        XCTAssertThrowsError(try BlockReschedule.apply(p, in: ctx, hooks: .init(forceSaveFailure: true)))
        XCTAssertNil(b.noBackToBackHalves)
    }

    func test_theScreen_suggestShowsItsAdvice_andLeavesTheSwitchOff() async throws {
        let ctx = try context(); let (b, s) = program(ctx)
        for x in s { x.items[0].exerciseId = x.dayLabel == "Day 1" || x.dayLabel == "Day 3" ? "dumbbell_fly" : "bulgarian_split_squat" }
        try ctx.save()
        pin(at(12, 11, 9))
        let window = try show(RestoreRestDaysFlow(meso: b, onFinish: {}).modelContext(ctx))
        defer { window.isHidden = true; window.rootViewController = nil }
        // The exact label: the footer under the button begins with the same word.
        try await until("Suggest") { self.button(RestoreRestDaysText.suggestTitle, in: window) != nil }
        XCTAssertTrue(button(RestoreRestDaysText.suggestTitle, in: window)!.accessibilityActivate())
        try await until("the advice") { self.element(RestPatternSuggestion.switchAdvice, in: window) != nil }
        XCTAssertNil(b.noBackToBackHalves)
        XCTAssertNil(element("Back up and save the switch", in: window), "nothing turned it on")
    }

    private func button(_ text: String, in window: UIWindow) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func find(_ o: NSObject) -> NSObject? {
            guard seen.insert(ObjectIdentifier(o)).inserted else { return nil }
            if o.isAccessibilityElement, o.accessibilityLabel == text { return o }
            for c in (o.accessibilityElements as? [NSObject] ?? []) + ((o as? UIView)?.subviews ?? []) { if let hit = find(c) { return hit } }
            return nil
        }
        return window.rootViewController.flatMap { find($0.view) }
    }

    func test_theScreen_hasTheSwitch_andItsLine() async throws {
        let ctx = try context(); let (b, _) = program(ctx); try ctx.save()
        pin(at(12, 11, 9))
        let window = try show(RestoreRestDaysFlow(meso: b, onFinish: {}).modelContext(ctx))
        defer { window.isHidden = true; window.rootViewController = nil }
        try await until("the switch") { self.element(RestoreRestDaysText.switchTitle, in: window) != nil }
        XCTAssertNotNil(element(RestoreRestDaysText.switchNote, in: window))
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

@MainActor
final class StillAheadExerciseEditTests: StillAheadTestCase {

    private func reached(_ b: Block) -> (replace: [Int], change: [Int], count: Int) {
        func days(_ s: [Session]) -> [Int] { s.map { cal.component(.day, from: $0.date) }.sorted() }
        let replace = SessionItemEditService.planReplace(meso: b.meso, dayLabel: "Upper A", from: "bench_press", to: "incline_db_press",
                                                         scope: .allRemaining, context: b.ctx, now: now)
        let change = SessionItemEditService.planChangePrescription(meso: b.meso, dayLabel: "Upper A", exerciseId: "bench_press",
                                                                   change: PrescriptionChange(setDelta: 1), now: now)
        let count = SessionItemEditService.sessionsInScope(meso: b.meso, dayLabel: "Upper A", exerciseId: "bench_press", now: now)
        return (days(replace.targets.map(\.session)), days(change.targets.map(\.session)), count)
    }

    func test_allRemaining_reachesAPastDatedUnstartedSession_onlyWhenFlexible() throws {
        for (style, days) in [(ScheduleStyle.fixed, [28]), (.flexible, [14, 21, 28])] {
            let r = reached(try make(style))
            XCTAssertEqual(r.replace, days, "replace, \(style)")
            XCTAssertEqual(r.change, days, "change, \(style)")
            XCTAssertEqual(r.count, days.count, "count, \(style)")
        }
    }

    func test_pastSkippedAndAddedSessions_areLeftAloneInBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now; b.second.skippedAt = now
            _ = try added(b)
            let r = reached(b)
            XCTAssertEqual([r.replace, r.change], [[28], [28]], "\(style)")
        }
    }

    func test_applying_writesThePastDatedSession_onFlexible() throws {
        let b = try make(.flexible)
        let plan = SessionItemEditService.planChangePrescription(meso: b.meso, dayLabel: "Upper A", exerciseId: "bench_press",
                                                                 change: PrescriptionChange(setDelta: 1), now: now)
        _ = try SessionItemEditService.applyChange(plan, in: b.ctx)
        XCTAssertEqual([b.first, b.second, b.next].map { $0.items[0].targetSets }, [4, 4, 4])
    }
}

@MainActor
final class StillAheadMaxLoadTests: StillAheadTestCase {

    private func clamped(_ b: Block) -> [Int] {
        SessionItemEditService.planClampToMax(meso: b.meso, exerciseId: "bench_press", max: 90, now: now)
            .targets.map { cal.component(.day, from: $0.date) }.sorted()
    }

    func test_aNewMax_lowersAPastDatedUnstartedSession_onlyWhenFlexible() throws {
        XCTAssertEqual(clamped(try make(.fixed)), [28])
        XCTAssertEqual(clamped(try make(.flexible)), [21, 28], "Dec 14 has no load to lower")
    }

    func test_pastSkippedAndAddedSessions_areLeftAloneInBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.second.skippedAt = now
            _ = try added(b)
            XCTAssertEqual(clamped(b), [28], "\(style)")
        }
    }
}

@MainActor
final class StillAheadCopyForwardTests: StillAheadTestCase {

    private func days(_ s: [Session]) -> [Int] { s.map { cal.component(.day, from: $0.date) }.sorted() }
    private func forward(_ b: Block) -> [Int] { days(ProgramPlanPropagationService.targets(from: b.done, in: b.ctx, now: now)) }
    private func toBlock(_ b: Block) -> [Int] { days(ProgramPlanPropagationService.blockTargets(from: b.done, in: b.ctx, now: now)) }

    func test_copyingAPlanForward_reachesPastDatedUnstartedSessions_onlyWhenFlexible() throws {
        for (style, expected) in [(ScheduleStyle.fixed, [28]), (.flexible, [14, 21, 28])] {
            let b = try make(style)
            XCTAssertEqual(forward(b), expected, "later weeks, \(style)")
            XCTAssertEqual(toBlock(b), expected, "apply to the block, \(style)")
        }
    }

    func test_pastSkippedAndAddedSessions_areLeftAloneInBothStyles() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now; b.second.skippedAt = now
            _ = try added(b)
            XCTAssertEqual(forward(b), [28], "\(style)")
            XCTAssertEqual(toBlock(b), [28], "\(style)")
        }
    }

    func test_theCopy_isWritten_toThePastDatedSession_onFlexible() throws {
        let b = try make(.flexible)
        b.done.items[0].targetRIR = 1
        ProgramPlanPropagationService.applyPlanEditsForward(from: b.done, in: b.ctx, now: now)
        XCTAssertEqual([b.first, b.second, b.next].map { $0.items[0].targetRIR }, [1, 1, 1])
    }
}

@MainActor
final class StillAheadInsertDeloadTests: StillAheadTestCase {

    private func weeks(_ b: Block) -> [Int] { SessionItemEditService.eligibleDeloadWeeks(meso: b.meso, now: now) }

    func test_aDeload_canGoInFrontOfAPastDatedWeek_onlyWhenFlexible() throws {
        XCTAssertEqual(weeks(try make(.fixed)), [4])
        let b = try make(.flexible)
        XCTAssertEqual(weeks(b), [2, 3, 4])
        let plan = SessionItemEditService.planInsertDeloadWeek(meso: b.meso, context: b.ctx, now: now)
        XCTAssertNil(plan.refusal); XCTAssertEqual(plan.weekIndex, 2)
        _ = try SessionItemEditService.insertDeloadWeek(plan, in: b.ctx)
        XCTAssertEqual([b.first, b.second, b.next].map(\.weekIndex), [3, 4, 5])
        XCTAssertEqual(b.meso.sessions.filter { $0.insertedDeload == true }.map(\.weekIndex), [2])
    }

    func test_aWeekHoldingAPastSkippedOrAddedSession_isNotEligibleInEitherStyle() throws {
        for style in ScheduleStyle.allCases {
            let b = try make(style)
            b.first.skippedAt = now                       // week 2
            _ = try added(b, day: 15)                     // week 2
            b.second.skippedAt = now                      // week 3
            XCTAssertEqual(weeks(b), [4], "\(style)")
        }
    }
}

@MainActor
final class StillAheadFatigueTests: StillAheadTestCase {

    private func late(_ b: Block) throws -> Int {
        let snapshot = SetRecordBuilder.build(sessions: try b.ctx.fetch(FetchDescriptor<Session>()))
        return FatigueMonitor.signals(in: snapshot, loadIncrementLb: 5, asOf: at(12, 29)).filter { $0.type == .missedSessions }.count
    }

    /// Dec 14 and 21 not done, Dec 28 done: two late sessions on Fixed days. A Flexible block has no lateness.
    func test_theLatenessSignal_isLeftOutForFlexible() throws {
        for (style, expected) in [(ScheduleStyle.fixed, 1), (.flexible, 0)] {
            let b = try make(style)
            done(b.next.items[0], reps: 8); b.next.status = .completed; try b.ctx.save()
            XCTAssertEqual(try late(b), expected, "\(style)")
        }
    }
}

/// Angela's Dec 25 20:33 backup, three days later with nothing logged (Dec 26's Lower C is behind her). TEST_RUNNER_EP_ANGELA_1225.
@MainActor
final class StillAheadAngelaBackupTests: XCTestCase {

    /// Every session's dates and every planned exercise's loads and notes, keyed by session and exercise.
    private func planned(_ c: ModelContainer) throws -> [String: String] {
        var out: [String: String] = [:]
        for s in try ModelContext(c).fetch(FetchDescriptor<Session>()) {
            let key = "\(s.date.formatted(.iso8601.year().month().day())) \(s.dayLabel ?? "-") \(s.id?.uuidString.prefix(4) ?? "?")"
            out["\(key) date"] = "\(s.date) planned \(s.plannedDate.map { "\($0)" } ?? "-")"
            for i in s.items {
                out["\(key) \(i.order).\(i.exerciseId)"] = "load \(i.suggestedLoad) \(i.plannedLoadsBySet) | \(i.coachNote ?? "-") | \(i.prescriptionNotes ?? "-")"
            }
        }
        return out
    }

    private func launch(_ path: String, _ style: ScheduleStyle) throws -> [String] {
        let sandbox = DefaultsSandbox()
        defer { sandbox.restore(); PlaceholderRefresh.clock = { Date() }; SessionScreenViewModel.clock = { Date() } }
        for k in UserDefaults.standard.dictionaryRepresentation().keys where k.hasSuffix(".completed") { UserDefaults.standard.removeObject(forKey: k) }
        let now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 3, to: XCTUnwrap(FixtureClock.exportedAt(path))))
        PlaceholderRefresh.clock = { now }; SessionScreenViewModel.clock = { now }
        let c = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        let active = try ctx.fetch(FetchDescriptor<MesoBlock>()).filter { $0.status == .active }
        XCTAssertEqual(active.count, 1)
        active.forEach { $0.scheduleStyle = style.rawValue }
        try ctx.save()
        let before = try planned(c)
        StartupBackfills.run(using: c)
        let after = try planned(c)
        return Set(before.keys).union(after.keys).sorted().filter { before[$0] != after[$0] }
            .map { "\($0): \(before[$0] ?? "-")  ->  \(after[$0] ?? "-")" }
    }

    func test_flexible_protectsTheLoads_whereFixedRewritesThem() throws {
        guard let path = ProcessInfo.processInfo.environment["EP_ANGELA_1225"] else { throw XCTSkip("set TEST_RUNNER_EP_ANGELA_1225") }
        let fixed = try launch(path, .fixed), flexible = try launch(path, .flexible)
        print("STYLE| fixed: \(fixed.count) changes"); fixed.forEach { print("STYLE|   \($0)") }
        print("STYLE| flexible: \(flexible.count) changes"); flexible.forEach { print("STYLE|   \($0)") }
        // The one change in either style: the blank Weighted Dead Bug plan (a fixed-load lift) is filled from the load last used.
        XCTAssertEqual(flexible.count, 1, "\(flexible)")
        XCTAssertTrue(flexible.first?.contains("custom_515d6349-cf9d-4d4a-bef8-9a2c8243c942: load 0.0 [0.0, 0.0, 0.0]") == true, "\(flexible)")
        XCTAssertTrue(flexible.first?.contains("->  load 10.0 [10.0, 10.0, 10.0]") == true, "\(flexible)")
        XCTAssertFalse(fixed.isEmpty, "precondition: the same three days on Fixed days do change the plan")
    }
}

@MainActor
final class FlexibleTodayTests: StillAheadTestCase {

    private func today(_ b: Block) -> Session? { TodaySessions.today(b.meso.sessions, now: now, calendar: cal) }
    private func upcoming(_ b: Block) -> [Int] { TodaySessions.upcoming(b.meso.sessions, now: now, calendar: cal).map { cal.component(.day, from: $0.date) } }

    func test_today_offersTheNextProgramSession_whateverItsDate() throws {
        let b = try make(.flexible)
        XCTAssertTrue(today(b) === b.first, "dated Dec 14, today is Dec 22")
        XCTAssertEqual(upcoming(b), [21, 28], "the rest of the block in program order, past-dated included")
        b.first.skippedAt = now
        XCTAssertTrue(today(b) === b.second, "a skipped one is passed over")
    }

    func test_today_fixedIsByDate() throws {
        let b = try make(.fixed)
        XCTAssertNil(today(b))
        XCTAssertEqual(upcoming(b), [28])
        b.second.date = at(12, 22, 12)
        XCTAssertTrue(today(b) === b.second)
    }

    func test_today_aSessionUnderWayComesFirst() throws {
        let b = try make(.flexible)
        b.next.items[0].actualReps = [8, 0, 0]; b.next.status = .inProgress
        XCTAssertTrue(today(b) === b.next)
        XCTAssertEqual(upcoming(b), [14, 21])
    }

    func test_today_aSessionAddedForTodayStillShows() throws {
        let b = try make(.flexible)
        let extra = try added(b, day: 22)
        XCTAssertTrue(today(b) === extra)
        XCTAssertEqual(upcoming(b), [14, 21, 28])
    }

    func test_today_anAddedSessionOfAnotherDayIsNotOffered() throws {
        let b = try make(.flexible)
        _ = try added(b, day: 15)
        XCTAssertTrue(today(b) === b.first)
    }

    func test_restToday_isOfferedOnlyForASessionDatedToday() throws {
        let b = try make(.flexible)
        XCTAssertFalse(TodaySessions.canRest(b.first, now: now, calendar: cal), "shown, but dated Dec 14")
        b.first.date = at(12, 22, 12)
        XCTAssertTrue(TodaySessions.canRest(b.first, now: now, calendar: cal))
    }
}

@MainActor
final class FlexibleMissedTests: StillAheadTestCase {

    private func missed(_ b: Block) -> (card: Int, row: Int) {
        (SessionItemEditService.recentlyMissed(in: b.meso.sessions, now: now, calendar: cal).count,
         SessionItemEditService.olderMissed(in: b.meso.sessions, now: now, calendar: cal).count)
    }

    func test_flexible_hasNoMissedCardAndNoMissedRow() throws {
        let fixed = try make(.fixed), flexible = try make(.flexible)
        for b in [fixed, flexible] { b.first.date = at(12, 14, 12); b.second.date = at(12, 21, 12); _ = try added(b) }
        XCTAssertEqual(missed(fixed).card, 1, "control")
        XCTAssertEqual(missed(fixed).row, 2, "control")
        XCTAssertEqual(missed(flexible).card, 0)
        XCTAssertEqual(missed(flexible).row, 0)
        XCTAssertEqual(SessionItemEditService.overdueSessions(in: flexible.meso.sessions, now: now, calendar: cal).count, 3,
                       "Restore rest days still takes them")
    }
}

@MainActor
final class FlexibleProgramTabTests: StillAheadTestCase {

    private func listed(_ b: Block) -> [Int] {
        ProgramWeekOrder.rows(ProgramListSessions.activeBlockFuture(b.meso.sessions, now: now, calendar: cal))
            .map { cal.component(.day, from: $0.date) }
    }

    func test_flexible_listsPastDatedSessions() throws {
        XCTAssertEqual(listed(try make(.fixed)), [28])
        XCTAssertEqual(listed(try make(.flexible)), [14, 21, 28])
    }

    func test_rows_areInProgramOrderForFlexible_andByDateForFixed() throws {
        for (style, expected) in [(ScheduleStyle.fixed, [23, 24, 28]), (.flexible, [28, 23, 24])] {
            let b = try make(style)
            b.first.date = at(12, 28, 12); b.second.date = at(12, 23, 12); b.next.date = at(12, 24, 12)
            XCTAssertEqual(listed(b), expected, "\(style)")
        }
    }

    func test_flexible_labelsAnUnstartedProgramDateEarliest() throws {
        let fixed = try make(.fixed), flexible = try make(.flexible)
        XCTAssertFalse(ProgramListSessions.dateText(fixed.first).hasPrefix("Earliest"))
        XCTAssertTrue(ProgramListSessions.dateText(flexible.first).hasPrefix("Earliest "))
        XCTAssertFalse(ProgramListSessions.dateText(flexible.done).hasPrefix("Earliest"), "done: that is its date")
        XCTAssertFalse(ProgramListSessions.dateText(try added(flexible)).hasPrefix("Earliest"), "the lifter chose it")
    }

    func test_flexible_countsEveryUnstartedSessionAsLeft() throws {
        XCTAssertEqual(MesoRemaining.of(try make(.fixed).meso, now: now, calendar: cal).remainingSessions, 1)
        XCTAssertEqual(MesoRemaining.of(try make(.flexible).meso, now: now, calendar: cal).remainingSessions, 3)
    }
}

@MainActor
final class FlexibleFirstSetTests: StillAheadTestCase {

    /// One session a week, the stored pattern two days apart: after Dec 14's (done on the 22nd) come the 24th and the 26th.
    private func block(_ style: ScheduleStyle = .flexible, gaps: [Int]? = [2]) throws -> Block {
        let b = try make(style)
        b.meso.dayGaps = gaps
        try b.ctx.save()
        return b
    }

    private func log(_ s: Session, set: Int = 1, in b: Block) throws {
        let vm = SessionScreenViewModel(session: s)
        let ex = try XCTUnwrap(vm.exercises.first)
        vm.updateActualLoad(exerciseID: ex.id, setIndex: set, text: "100")
        vm.updateActualReps(exerciseID: ex.id, setIndex: set, text: "8")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: set, context: b.ctx)
        XCTAssertGreaterThan(s.items[0].actualReps.count >= set ? s.items[0].actualReps[set - 1] : 0, 0, "the set is logged")
    }

    private func days(_ b: Block) -> [Int] { [b.first, b.second, b.next].map { cal.component(.day, from: $0.date) } }

    func test_theFirstSet_movesTheSessionToToday_andLaysTheLaterOnesFromThere() throws {
        let b = try block()
        _ = SessionScreenViewModel(session: b.first)
        XCTAssertEqual(days(b), [14, 21, 28], "opening moves nothing")
        try log(b.first, in: b)
        XCTAssertEqual(days(b), [22, 24, 26])
        XCTAssertEqual(cal.component(.day, from: try XCTUnwrap(b.second.plannedDate)), 24)
        XCTAssertEqual(cal.component(.day, from: b.done.date), 7)
    }

    func test_theScreensTitle_showsTheNewDateAtOnce() throws {
        let b = try block()
        let vm = SessionScreenViewModel(session: b.first)
        let before = vm.title, ex = try XCTUnwrap(vm.exercises.first)
        vm.updateActualLoad(exerciseID: ex.id, setIndex: 1, text: "100")
        vm.updateActualReps(exerciseID: ex.id, setIndex: 1, text: "8")
        vm.handleSetLogged(exerciseID: ex.id, setIndex: 1, context: b.ctx)
        XCTAssertNotEqual(vm.title, before)
        XCTAssertEqual(vm.title, b.first.date.formatted(date: .abbreviated, time: .omitted))
    }

    func test_fixed_movesNothing() throws {
        let b = try block(.fixed)
        try log(b.first, in: b)
        XCTAssertEqual(days(b), [14, 21, 28])
    }

    func test_onlyTheFirstSetMovesDates() throws {
        let b = try block()
        try log(b.first, in: b)
        b.second.date = at(12, 30, 12); try b.ctx.save()
        try log(b.first, set: 2, in: b)
        XCTAssertEqual(days(b), [22, 30, 26])
    }

    func test_anAddedSessionsFirstSet_movesNothing() throws {
        let b = try block()
        try log(try added(b), in: b)
        XCTAssertEqual(days(b), [14, 21, 28])
    }

    func test_aLayoutThatFails_stillLogs_andIsTriedAgainAtTheNextFirstSet() throws {
        let b = try block(gaps: nil)
        try log(b.first, in: b)
        XCTAssertEqual(days(b), [22, 21, 28], "logged and dated today; no pattern, so the rest stay")
        b.meso.dayGaps = [2]; try b.ctx.save()
        pin(at(12, 23, 9))
        try log(b.second, in: b)
        XCTAssertEqual(days(b), [22, 23, 25])
    }

    func test_aLayoutWhoseSaveFails_putsTheDatesBack() throws {
        let b = try block()
        BlockReschedule.followFirstSet(of: b.first, context: b.ctx, now: now, calendar: cal, hooks: .init(forceSaveFailure: true))
        XCTAssertEqual(days(b), [22, 21, 28])
    }
}
