import XCTest
import SwiftData
import SwiftUI
@testable import ElitePerformance

/// One definition of a week: meso weeks in a block, for every weekly figure.
@MainActor
final class MesoWeekTests: XCTestCase {
    private var keep: [ModelContainer] = []
    private var sandbox: DefaultsSandbox!
    private var window: UIWindow?

    override func setUp() async throws { sandbox = DefaultsSandbox() }
    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        sandbox.restore()
    }

    // MARK: - Fixtures

    private var today: Date { Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600) }
    private func day(_ n: Int) -> Date { Calendar.current.date(byAdding: .day, value: n, to: today)! }

    private func context() throws -> ModelContext {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        keep.append(c)
        return c.mainContext
    }

    private func block(_ ctx: ModelContext, style: ScheduleStyle = .fixed, status: MesoStatus = .active, start: Int = -60) -> MesoBlock {
        let b = MesoBlock(name: "B", startDate: day(start), status: status, totalWeeks: 12)
        if style == .flexible { b.scheduleStyle = style.rawValue }
        ctx.insert(b)
        return b
    }

    /// A session of `sets` sets of leg extensions; `done` logs them.
    @discardableResult
    private func session(_ ctx: ModelContext, _ b: MesoBlock, week: Int, on d: Int, sets: Int = 3, done: Bool = true, deload: Bool = false) -> Session {
        let i = SessionItem(order: 1, exerciseId: "leg_extension", targetReps: 10, targetSets: sets, targetRIR: 2, suggestedLoad: 100, repMin: 8, repMax: 12)
        i.plannedRepsBySet = Array(repeating: 10, count: sets); i.plannedLoadsBySet = Array(repeating: 100, count: sets)
        i.plannedRIRsBySet = Array(repeating: 2, count: sets)
        if deload { i.waveRaw = "deload" }
        let s = Session(date: day(d), status: .planned, weekIndex: week, dayLabel: "Legs", items: [i])
        s.plannedDate = day(d)
        s.meso = b
        ctx.insert(s)
        if done { finish(s) }
        return s
    }

    private func finish(_ s: Session) {
        for i in s.items {
            i.actualReps = Array(repeating: 10, count: i.targetSets)
            i.actualLoads = Array(repeating: 100, count: i.targetSets)
            i.isCompleted = true
        }
        s.status = .completed
        s.date = min(s.date, Date())          // as the app does: completing moves the date to the completion time
        s.completedAt = s.date
    }

    private func card(_ ctx: ModelContext) -> MuscleVolumeSummary {
        AnalyticsView.compute(in: ctx, unit: .lb, mesoCutoff: .distantPast).volume!
    }
    private func table(_ ctx: ModelContext, _ b: MesoBlock) -> MuscleVolumeSummary { MesoMuscleSection.summary(of: b, in: ctx) }
    private func quads(_ s: MuscleVolumeSummary) -> Double? { s.rows.first { $0.muscle == .quads }?.average }
    private func numbers(_ s: MuscleVolumeSummary) -> [String] {
        s.rows.map { "\($0.muscle.rawValue) \($0.average) \($0.directAverage) \($0.status.rawValue)" }
    }
    private func snapshot(_ ctx: ModelContext) throws -> AnalyticsSnapshot {
        AnalyticsEngine(sessions: try ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil).snapshot
    }

    /// Weeks 1...n complete, one session each with `sets[w]` sets, then a week in progress.
    private func longBlock(_ ctx: ModelContext, sets: [Int]) -> MesoBlock {
        let b = block(ctx)
        for (w, n) in sets.enumerated() { session(ctx, b, week: w + 1, on: -7 * (sets.count - w), sets: n) }
        session(ctx, b, week: sets.count + 1, on: -1, sets: 2)
        session(ctx, b, week: sets.count + 1, on: 2, done: false)
        return b
    }

    // MARK: - What a week is

    private func slot(_ week: Int, _ d: Int, _ done: Bool, added: Bool = false) -> TrainingWeek.Slot {
        TrainingWeek.Slot(week: week, date: day(d), isResolved: done, isPerformed: done, isAdded: added)
    }
    private func progress(_ slots: [TrainingWeek.Slot], flexible: Bool = false, finished: Bool = false) -> Int? {
        TrainingWeek.inProgress(slots, flexible: flexible, blockFinished: finished, asOf: today)
    }

    func test_fixedDays_aWeekIsInProgressWhileASessionOfItCanStillBeDone() {
        XCTAssertEqual(progress([slot(1, -1, true), slot(1, 0, false), slot(2, 6, false)]), 1, "one is due today")
        XCTAssertEqual(progress([slot(1, -1, true), slot(1, -1, true), slot(2, 6, false)]), 2, "all done: the next week")
        XCTAssertEqual(progress([slot(1, -3, true), slot(1, -1, false), slot(2, 4, false)]), 2, "the open one is past")
        XCTAssertEqual(progress([slot(1, -3, true), slot(1, 3, false), slot(2, 1, true), slot(2, 5, false)]), 2, "a later week has been trained")
        XCTAssertNil(progress([slot(1, -3, true), slot(1, 3, false)], finished: true), "a finished block has none")
    }

    func test_flexible_aPassIsOverWhenItsProgramSessionsAre_whateverTheDates() {
        XCTAssertEqual(progress([slot(1, -30, true), slot(1, -20, false), slot(2, -10, false)], flexible: true), 1)
        XCTAssertEqual(progress([slot(1, -30, true), slot(1, -20, false), slot(2, -10, true), slot(2, -9, false)], flexible: true), 1)
        XCTAssertEqual(progress([slot(1, -30, false), slot(2, -10, true), slot(2, -9, true), slot(3, -8, false)], flexible: true), 3)
        XCTAssertEqual(progress([slot(1, -3, true), slot(1, -2, false, added: true), slot(2, 1, false)], flexible: true), 2,
                       "a session the lifter added is no part of a pass")
    }

    func test_aMesoWeekThatCrossesACalendarMonday_isOneWeek() throws {
        let ctx = try context(), b = block(ctx)
        // eight days apart at most: whatever today is, a Monday falls between some of them
        for d in [-9, -7, -5, -3, -1] { session(ctx, b, week: 1, on: d) }
        session(ctx, b, week: 2, on: 2, done: false)
        try ctx.save()
        let weeks = MuscleVolume.weekly(in: try snapshot(ctx), mesoKey: b.id!.uuidString, asOf: Date())
        XCTAssertEqual(weeks.map(\.mesoWeek), [1, 2])
        XCTAssertEqual(weeks.first?.sets[.quads], 15)
        XCTAssertEqual(weeks.first?.completedSessions, 5); XCTAssertEqual(weeks.first?.plannedSessions, 5)
        XCTAssertEqual(weeks.map(\.isComplete), [true, false])
    }

    func test_trainingInNoBlock_keepsCalendarWeeks() throws {
        let ctx = try context(), b = block(ctx)
        for d in [-15, -8, -1] { let s = session(ctx, b, week: 1, on: d); s.meso = nil }
        try ctx.save()
        let weeks = MuscleVolume.weekly(in: try snapshot(ctx), mesoKey: "none", asOf: Date())
        XCTAssertEqual(weeks.count, 3)
        XCTAssertEqual(weeks.map(\.mesoWeek), [nil, nil, nil])
    }

    // MARK: - Averages and the week in progress

    func test_theWeekInProgress_isInNoAverage_andIsShownOnItsOwn() throws {
        let ctx = try context(), b = longBlock(ctx, sets: [8, 10])
        try ctx.save()
        for s in [card(ctx), table(ctx, b)] {
            XCTAssertEqual(s.averagedWeeks, 2)
            XCTAssertEqual(quads(s), 9)
            XCTAssertEqual(s.current?.mesoWeek, 3)
            XCTAssertEqual(s.current?.sets[.quads], 2)
            XCTAssertEqual(s.current.map(ThisWeekSoFar.sessionsLine), "1 of 2 sessions done")
            let shown = s.current.map { week in ThisWeekSoFar.rows(week, ranges: s.ranges).map { row in row.sets } }
            XCTAssertEqual(shown, ["2.0"])
        }
    }

    func test_weekOne_stillInProgress_hasNoAverage() throws {
        let ctx = try context(), b = block(ctx, start: -3)
        session(ctx, b, week: 1, on: -2)
        session(ctx, b, week: 1, on: 1, done: false)
        try ctx.save()
        for s in [card(ctx), table(ctx, b)] {
            XCTAssertEqual(s.averagedWeeks, 0)
            XCTAssertFalse(s.isEmpty)
            XCTAssertEqual(s.current?.mesoWeek, 1)
        }
    }

    func test_fourCountingWeeksOrFewer_theCardAndTheTableAreIdentical() throws {
        for sets in [[6], [6, 9, 12], [6, 9, 12, 15]] {
            let ctx = try context(), b = longBlock(ctx, sets: sets)
            try ctx.save()
            let c = card(ctx), t = table(ctx, b)
            XCTAssertEqual(numbers(c), numbers(t), "\(sets)")
            XCTAssertEqual(c.averagedWeeks, t.averagedWeeks)
            XCTAssertEqual(c.current, t.current)
            XCTAssertEqual(quads(c), Double(sets.reduce(0, +)) / Double(sets.count))
        }
    }

    func test_aLongerBlock_eachIsTheSharedFunctionWithItsOwnWindow() throws {
        let ctx = try context(), b = longBlock(ctx, sets: [20, 18, 16, 6, 8, 10, 12])
        try ctx.save()
        let weeks = MuscleVolume.weekly(in: try snapshot(ctx), mesoKey: b.id!.uuidString, asOf: Date())
        let four = MuscleVolume.countingWeeks(weeks, last: 4), all = MuscleVolume.countingWeeks(weeks)
        let c = card(ctx), t = table(ctx, b)
        XCTAssertEqual(quads(c), MuscleVolume.averages(four)[.quads]); XCTAssertEqual(quads(c), 9)
        XCTAssertEqual(c.averagedWeeks, four.count); XCTAssertEqual(c.averagedWeeks, 4)
        XCTAssertEqual(quads(t), MuscleVolume.averages(all)[.quads]); XCTAssertEqual(quads(t), 90.0 / 7)
        XCTAssertEqual(t.averagedWeeks, all.count); XCTAssertEqual(t.averagedWeeks, 7)
        XCTAssertEqual(c.current, t.current)
    }

    func test_deloadAndShortWeeks_areLeftOut_andTheCardReachesBackForFour() throws {
        let ctx = try context(), b = block(ctx)
        for w in 1...3 { session(ctx, b, week: w, on: -7 * (8 - w), sets: 10) }
        session(ctx, b, week: 4, on: -30, sets: 2)                              // 1 of 2: under 70%
        session(ctx, b, week: 4, on: -29, done: false)
        session(ctx, b, week: 5, on: -21, sets: 3, deload: true)
        for w in 6...7 { session(ctx, b, week: w, on: -7 * (8 - w), sets: 14) }
        session(ctx, b, week: 8, on: 1, done: false)
        try ctx.save()
        XCTAssertEqual(card(ctx).averagedWeeks, 4)
        XCTAssertEqual(quads(card(ctx)), 12, "weeks 2, 3, 6 and 7")
        XCTAssertEqual(table(ctx, b).averagedWeeks, 5)
        XCTAssertEqual(quads(table(ctx, b)), 58.0 / 5)
    }

    func test_whenNoWeekCounts_thereIsNoAverage() throws {
        let ctx = try context(), b = block(ctx)
        session(ctx, b, week: 1, on: -14, deload: true)
        session(ctx, b, week: 2, on: 1, done: false)
        try ctx.save()
        XCTAssertEqual(card(ctx).averagedWeeks, 0)
        XCTAssertEqual(table(ctx, b).averagedWeeks, 0)
    }

    func test_theBlockComparison_averagesTheSameWeeks() throws {
        let ctx = try context()
        let old = block(ctx, status: .archived, start: -120)
        for w in 1...2 { session(ctx, old, week: w, on: -100 + 7 * w, sets: 9) }
        let b = longBlock(ctx, sets: [20, 6, 8, 10, 12])
        try ctx.save()
        let engine = AnalyticsEngine(sessions: try ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil)
        let c = try XCTUnwrap(engine.mesoComparison(blocks: [old, b], customs: [], profile: nil, currentKey: b.id!.uuidString))
        let row = try XCTUnwrap(c.muscles.first { $0.muscle == .quads })
        XCTAssertEqual(row.currentAverage, quads(card(ctx)))
        XCTAssertEqual(row.currentAverage, 9); XCTAssertEqual(c.currentWeeksAveraged, 4)
        XCTAssertEqual(row.previousAverage, 9); XCTAssertEqual(c.previousWeeksAveraged, 2)
    }

    func test_theHeaderNamesTheWeekInProgress() throws {
        let ctx = try context(), b = block(ctx)
        // week 1 has one session still open, dated today; week 2 starts tomorrow: the header and the figures say week 1
        session(ctx, b, week: 1, on: -2)
        session(ctx, b, week: 1, on: 0, done: false)
        session(ctx, b, week: 2, on: 1, done: false)
        session(ctx, b, week: 3, on: 8, done: false)
        try ctx.save()
        XCTAssertEqual(MesoHeader.of(b).currentWeek, table(ctx, b).current?.mesoWeek)
        XCTAssertEqual(MesoHeader.of(b).currentWeek, 1)
        // week 2 done ahead of time: the week in progress moves on, though its sessions are not past
        for s in b.sessions where s.status != .completed && s.weekIndex < 3 { finish(s) }
        try ctx.save()
        XCTAssertEqual(MesoHeader.of(b).currentWeek, 3)
        XCTAssertEqual(table(ctx, b).current?.mesoWeek, 3)
    }

    func test_aFlexiblePass_countsItsSessionsAsPlanned() throws {
        let ctx = try context(), b = block(ctx, style: .flexible)
        for d in [-20, -18] { session(ctx, b, week: 1, on: d) }
        session(ctx, b, week: 2, on: -16)
        session(ctx, b, week: 2, on: -14, done: false)
        try ctx.save()
        let s = card(ctx)
        XCTAssertEqual(s.weeks.map(\.sessionsText), ["2/2"])
        XCTAssertEqual(s.current?.mesoWeek, 2)
        XCTAssertEqual(s.current.map(ThisWeekSoFar.sessionsLine), "1 of 2 sessions done")
    }

    func test_theCaptionsSayWhichWeeks() throws {
        let ctx = try context(), b = longBlock(ctx, sets: [6, 6, 6, 6, 6])
        try ctx.save()
        XCTAssertEqual(MuscleVolumeSection.averageCaption(card(ctx)), "Average of the last 4 complete, counting meso weeks.")
        XCTAssertTrue(MesoMuscleSection.averageCaption(table(ctx, b)).hasPrefix("Average of the complete, counting weeks across this block (5 weeks)."))
    }

    func test_aWeekInProgress_thatIsMostlyDone_isInNoBlockComparison() throws {
        let ctx = try context()
        let old = block(ctx, status: .archived, start: -120)
        for w in 1...2 { session(ctx, old, week: w, on: -100 + 7 * w, sets: 9) }
        let b = block(ctx)
        for w in 1...2 { session(ctx, b, week: w, on: -7 * (3 - w), sets: 10) }
        for d in [-3, -2, -1] { session(ctx, b, week: 3, on: d, sets: 2) }        // 3 of 4: past the 70% mark, not over
        session(ctx, b, week: 3, on: 1, done: false)
        try ctx.save()
        let engine = AnalyticsEngine(sessions: try ctx.fetch(FetchDescriptor<Session>()), customExercises: [], bodyWeight: nil)
        let c = try XCTUnwrap(engine.mesoComparison(blocks: [old, b], customs: [], profile: nil, currentKey: b.id!.uuidString))
        let row = try XCTUnwrap(c.muscles.first { $0.muscle == .quads })
        XCTAssertEqual(c.currentWeeksAveraged, 2)
        XCTAssertEqual(row.currentAverage, 10)
        XCTAssertEqual(row.currentAverage, quads(card(ctx)))
    }

    func test_aWeekTrainedAhead_movesTheHeaderOn_thoughASessionIsStillDueToday() throws {
        let ctx = try context(), b = block(ctx)
        session(ctx, b, week: 1, on: -2)
        session(ctx, b, week: 1, on: 0, done: false)
        finish(session(ctx, b, week: 2, on: 1, done: false))                      // done ahead of its day
        session(ctx, b, week: 2, on: 2, done: false)
        try ctx.save()
        XCTAssertEqual(table(ctx, b).current?.mesoWeek, 2)
        XCTAssertEqual(MesoHeader.of(b).currentWeek, 2)
    }

    func test_aFlexiblePass_doesNotPlanASessionTheLifterAdded() throws {
        let ctx = try context(), b = block(ctx, style: .flexible)
        for (n, d) in [-20, -18].enumerated() { session(ctx, b, week: 1, on: d).programIndex = n }
        session(ctx, b, week: 1, on: -17)                                         // added by the lifter
        session(ctx, b, week: 2, on: -16).programIndex = 2
        session(ctx, b, week: 2, on: -14, done: false).programIndex = 3
        try ctx.save()
        XCTAssertEqual(card(ctx).weeks.map(\.sessionsText), ["2/2"])
    }

    // MARK: - The range and label on the week in progress

    /// One complete week of 2 quad sets, then a week in progress with `sets` done, for a lifter whose quad range is 4–6.
    private func weekInProgress(_ sets: Int) throws -> (card: MuscleVolumeSummary, table: MuscleVolumeSummary) {
        let ctx = try context(), b = block(ctx)
        let profile = UserProfile()
        var ranges = MuscleVolumeRanges.defaults
        ranges[.quads] = MuscleSetRange(min: 4, max: 6)
        profile.muscleSetRanges = ranges
        ctx.insert(profile)
        session(ctx, b, week: 1, on: -7, sets: 2)
        session(ctx, b, week: 2, on: -1, sets: sets)
        session(ctx, b, week: 2, on: 2, done: false)
        try ctx.save()
        return (card(ctx), table(ctx, b))
    }

    private func soFar(_ s: MuscleVolumeSummary) throws -> [String] {
        let week = try XCTUnwrap(s.current)
        return ThisWeekSoFar.rows(week, ranges: s.ranges).filter { $0.muscle == .quads }
            .map { "\($0.sets) \($0.range) \($0.status?.rawValue ?? "-")" }
    }

    private func check(_ sets: Int, reads expected: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let w = try weekInProgress(sets)
        XCTAssertEqual(try soFar(w.card), [expected], "Analytics", file: file, line: line)
        XCTAssertEqual(try soFar(w.table), [expected], "Meso Summary", file: file, line: line)
    }

    func test_soFar_underTheRange_showsTheRangeAndNoLabel() throws {
        try check(3, reads: "3.0 4–6 -")
    }

    func test_soFar_insideTheRange_saysWithin_atBothEndsToo() throws {
        try check(4, reads: "4.0 4–6 within")
        try check(5, reads: "5.0 4–6 within")
        try check(6, reads: "6.0 4–6 within")
    }

    func test_soFar_overTheRange_saysAbove() throws {
        try check(7, reads: "7.0 4–6 above")
    }

    func test_aCompletedWeekUnderTheRange_stillSaysBelow_inTheAverage() throws {
        let w = try weekInProgress(3)
        for s in [w.card, w.table] {
            let row = try XCTUnwrap(s.rows.first { $0.muscle == .quads })
            XCTAssertEqual(row.average, 2)
            XCTAssertEqual(row.status, .below)
        }
    }

    // MARK: - The trend line

    /// Eight complete weeks (a deload and a short one among them) and a ninth in progress.
    private func eightWeeksAndOne(_ ctx: ModelContext) throws -> MuscleVolumeSummary {
        let b = block(ctx)
        for w in 1...8 {
            session(ctx, b, week: w, on: -7 * (9 - w), sets: 10, deload: w == 3)
            if w == 4 { for d in [1, 2] { session(ctx, b, week: w, on: -7 * (9 - w) + d, done: false) } }
        }
        session(ctx, b, week: 9, on: -1, sets: 2)
        session(ctx, b, week: 9, on: 1, done: false)
        try ctx.save()
        return card(ctx)
    }

    func test_theTrendLine_hasTheCompleteWeeks_andKnowsWhichTheAverageCovers() throws {
        let ctx = try context()
        let row = try XCTUnwrap(try eightWeeksAndOne(ctx).rows.first { $0.muscle == .quads })
        XCTAssertEqual(row.series.count, 8, "no point for the week in progress")
        XCTAssertEqual(row.covered, [false, false, false, false, true, true, true, true],
                       "weeks 1 and 2 are older than the last four, 3 is a deload, 4 is short")
    }

    func test_theTrendLine_drawsCoveredWeeksSolid_andTheOthersHollow() throws {
        let ctx = try context()
        let row = try XCTUnwrap(try eightWeeksAndOne(ctx).rows.first { $0.muscle == .quads })
        let width: CGFloat = 300, scale: CGFloat = 4
        let renderer = ImageRenderer(content: MuscleVolumeRow(row: row).frame(width: width).background(Color.white).environment(\.colorScheme, .light))
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawing = try XCTUnwrap(CGContext(data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        drawing.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        // the line is 72 x 24, before the 52-wide value column and its 10 of spacing, centred in the row
        let left = width - 52 - 10 - 72, top = (CGFloat(image.height) / scale - 24) / 2, peak = max(row.series.max() ?? 0, 1)
        let solid = row.series.enumerated().map { i, v -> Bool in
            let x = left + 72 * CGFloat(i) / CGFloat(row.series.count - 1), y = top + 24 * (1 - CGFloat(v / peak)) * 0.9 + 2
            let at = (Int(y * scale) * image.width + Int(x * scale)) * 4
            return !(pixels[at] > 245 && pixels[at + 1] > 245 && pixels[at + 2] > 245)
        }
        XCTAssertEqual(solid, row.covered)
    }

    // MARK: - The Meso Summary reads again

    func test_theMesoSummary_readsAgainWhenASessionIsFinished() async throws {
        let ctx = try context()
        let old = block(ctx, status: .archived, start: -120)
        session(ctx, old, week: 1, on: -100)
        let b = longBlock(ctx, sets: [8, 8])
        try ctx.save()
        RecomputeCounter.reset()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let w = UIWindow(windowScene: scene)
        // tall, so every section is built
        w.frame = CGRect(x: 0, y: 0, width: 390, height: 6000)
        w.rootViewController = UIHostingController(rootView: MesoSummaryView(meso: b, onNextBlock: { _ in }).injectLoadUnit().modelContainer(ctx.container))
        w.makeKeyAndVisible()
        window = w
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func counts() -> [Int] { ["mesoSummary", "mesoMuscle", "mesoComparison"].map { RecomputeCounter.counts(for: ctx.container)[$0] ?? 0 } }
        let before = counts()
        XCTAssertTrue(before.allSatisfy { $0 > 0 }, "\(before)")
        finish(try XCTUnwrap(b.sessions.first { $0.status == .planned }))
        try ctx.save()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let after = counts()
        XCTAssertTrue(zip(before, after).allSatisfy { $1 > $0 }, "\(before) then \(after)")
    }
}
