import XCTest
import SwiftData
@testable import ElitePerformance

final class SessionItemEditServiceNextMesoTests: XCTestCase {

    private typealias Service = SessionItemEditService

    private var container: ModelContainer!   // keeps the in-memory store alive for the test

    // MARK: - Fixtures (same shapes as SessionItemEditServiceTests)

        private func cal() -> Calendar { Calendar(identifier: .gregorian) }

        private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        cal().date(from: DateComponents(year: y, month: m, day: d))!
    }

        /// The real 10-week DUP block (Fri Sep 25 2026 start, six days a week). `convert12` runs the
    /// production 10 -> 12 week conversion on it.
    private func makeBlock(convert12: Bool = false) throws -> (ModelContext, MesoBlock) {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
                             UserProfile.self, User.self, CustomExercise.self, AppState.self])
        let c = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = c
        let ctx = ModelContext(c)
        ctx.insert(User(units: .lb, progressionEnabled: true))
        try DUPProgramSeeder.seed(
            startDate: date(2026, 9, 25), trainingWeekdays: [1, 2, 3, 4, 6, 7], context: ctx,
            template: DUP10WeekTemplate.template, calendar: cal(),
            mesoName: "10-Week DUP Meso", mesoStatus: .active
        )
        let block = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first)
        if convert12 {
            try DUPMesoLengthConversion.apply(block: block, context: ctx, calendar: cal())
            XCTAssertEqual(block.totalWeeks, 12)
        }
        try ctx.save()
        return (ctx, block)
    }

        private func sessions(_ block: MesoBlock) -> [Session] { block.sessions.sorted { $0.date < $1.date } }

        /// A day type + exercise that recurs through the block, and a replacement the block never uses.
    private func pick(_ block: MesoBlock) throws -> (day: String, x: String, y: String) {
        let first = try XCTUnwrap(sessions(block).first)
        let day = try XCTUnwrap(first.dayLabel)
        let x = try XCTUnwrap(first.items.sorted { $0.order < $1.order }.first {
            !ExerciseCatalog.isBodyweight(exerciseId: $0.exerciseId)
        }).exerciseId
        let used = Set(block.sessions.flatMap(\.items).map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) })
        let y = try XCTUnwrap(ExerciseCatalog.all.first {
            !used.contains($0.id) && !ExerciseCatalog.isBodyweight(exerciseId: $0.id)
        }).id
        return (day, x, y)
    }

        private func item(_ s: Session, _ id: String) -> SessionItem? {
        s.items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: id) }
    }

        /// Writes a finished performance onto `item` and completes its session.
    private func complete(_ s: Session, item: SessionItem, load: Double, reps: Int = 8) {
        let n = max(1, item.targetSets)
        item.actualLoads = Array(repeating: load, count: n)
        item.actualReps = Array(repeating: reps, count: n)
        item.actualRIRs = Array(repeating: 2, count: n)
        item.isCompleted = true
        s.status = .completed
    }

        private func plan(_ block: MesoBlock, _ ctx: ModelContext, _ p: (day: String, x: String, y: String),
                      scope: Service.ReplaceScope = .allRemaining, now: Date) -> Service.ReplacePlan {
        Service.planReplace(meso: block, dayLabel: p.day, from: p.x, to: p.y, scope: scope, context: ctx, now: now)
    }

    /// Every stored field of every session and item in the store, as one comparable string.
    private func fullSnapshot(_ ctx: ModelContext) throws -> [String] {
        var out: [String] = []
        let all = try ctx.fetch(FetchDescriptor<Session>()).sorted { ($0.date, $0.weekIndex, $0.dayLabel ?? "") < ($1.date, $1.weekIndex, $1.dayLabel ?? "") }
        for s in all {
            out.append("S|\(s.date.timeIntervalSince1970)|\(s.status.rawValue)|\(s.weekIndex)|\(s.dayLabel ?? "")|\(s.programIndex.map(String.init) ?? "")|\(s.sessionNotes ?? "")|\(s.items.count)")
            for i in s.items.sorted(by: { ($0.order, $0.exerciseId) < ($1.order, $1.exerciseId) }) {
                let opt: (Int?) -> String = { $0.map(String.init) ?? "-" }
                out.append([
                    "I", i.id?.uuidString ?? "", "\(i.order)", i.exerciseId, i.exerciseNameSnapshot ?? "-",
                    "\(i.targetReps)", "\(i.targetSets)", "\(i.targetRIR)", "\(i.suggestedLoad)",
                    i.waveRaw ?? "-", i.priorityRaw ?? "-", opt(i.setMin), opt(i.setMax), opt(i.repMin), opt(i.repMax),
                    opt(i.targetRIRMin), opt(i.targetRIRMax), i.intensifierRaw ?? "-", i.intensifierNotes ?? "-", i.prescriptionNotes ?? "-",
                    "\(i.logs.count)", "\(i.plannedRepsBySet)", "\(i.plannedLoadsBySet)", "\(i.plannedRIRsBySet)", "\(i.planEdited)",
                    "\(i.actualReps)", "\(i.actualLoads)", "\(i.actualRIRs)", "\(i.usedRestPauseFlags)", "\(i.restPausePatternsBySet)",
                    "\(i.dropSetPatternsBySet)", "\(i.setFeedbackBySet)", "\(i.pumpRatingsBySet)", "\(i.isCompleted)", "\(i.isPR)",
                    i.coachNote ?? "-", i.loadOverrideReasonRaw ?? "-", i.nextSuggestedLoad.map { "\($0)" } ?? "-",
                ].joined(separator: "|"))
            }
        }
        return out
    }

    // MARK: - Start next meso: plan (M2)

    private var nextNow: Date { date(2026, 9, 20) }                     // before the fixture block starts

    private func nextPlan(_ block: MesoBlock, _ ctx: ModelContext, start: Date? = nil, end: Bool = true,
                          now: Date? = nil) -> Service.NextMesoPlan {
        Service.planNextMeso(meso: block, name: "Next", startDate: start, endOldMesoNow: end,
                             context: ctx, now: now ?? nextNow)
    }

    private func weekday(_ d: Date) -> Int { Calendar.current.component(.weekday, from: d) }

    /// A block of any template, seeded by the real seeder.
    private func makeTemplateBlock(_ template: ProgramTemplate, weekdays: [Int], start: Date) throws -> (ModelContext, MesoBlock) {
        let schema = Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
                             UserProfile.self, User.self, CustomExercise.self, AppState.self])
        let c = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = c
        let ctx = ModelContext(c)
        ctx.insert(User(units: .lb, progressionEnabled: true))
        try DUPProgramSeeder.seed(startDate: start, trainingWeekdays: weekdays, context: ctx, template: template,
                                  calendar: cal(), mesoName: template.name, mesoStatus: .active)
        let block = try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first)
        try ctx.save()
        return (ctx, block)
    }

    func test_next_12weekBlock_layoutKeepsLettersWeekdaysAndContiguousNumbering() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let old = sessions(block)
        let result = nextPlan(block, ctx)
        XCTAssertTrue(result.refusals.isEmpty, "\(result.refusals)")
        XCTAssertEqual(result.weeks, 12)
        XCTAssertEqual(result.sessions.count, 72)
        XCTAssertEqual(result.sessions.map(\.programIndex), Array(1...72))
        XCTAssertEqual(result.sessions.map(\.date), result.sessions.map(\.date).sorted())
        XCTAssertEqual(Set(result.sessions.map(\.weekIndex)), Set(1...12))
        let pattern = ["a", "b", "c", "a", "b", "c", "a", "b", "c", "a", "b", "c"]
        for s in result.sessions { XCTAssertEqual(s.letter, pattern[s.weekIndex - 1]) }
        // Weekday per day type is the old one; the first session lands on the first old weekday, on/after the default start.
        for s in result.sessions {
            let o = try XCTUnwrap(old.first { $0.dayLabel == s.dayLabel })
            XCTAssertEqual(weekday(s.date), weekday(o.date), s.dayLabel ?? "")
        }
        let defaultStart = try XCTUnwrap(Service.defaultNextMesoStart(for: block))
        XCTAssertEqual(defaultStart, Calendar.current.startOfDay(for: old.last!.date.addingTimeInterval(2 * 86400)), "after the rest day that follows the last session")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(result.sessions.first).date, defaultStart)
        XCTAssertEqual(weekday(try XCTUnwrap(result.sessions.first).date), weekday(old.first!.date))
        XCTAssertEqual(result.sessionsToDelete.count, 72, "everything is planned and in the future")
        // Items: prescription copied, arrays sized, no history -> nothing to seed.
        for s in result.sessions {
            for i in s.items {
                XCTAssertEqual(i.plannedReps.count, i.targetSets)
                XCTAssertEqual(i.waveRaw?.lowercased(), s.letter)
                XCTAssertTrue(i.seedSource == .none || i.seedSource == .bodyweight)
                XCTAssertEqual(i.seed, 0)
            }
        }
        XCTAssertFalse(result.previewLines().isEmpty)
    }

    func test_next_isPure() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let before = try fullSnapshot(ctx)
        _ = nextPlan(block, ctx)
        XCTAssertEqual(try fullSnapshot(ctx), before)
        XCTAssertEqual(try ctx.fetch(FetchDescriptor<MesoBlock>()).count, 1)
    }

    func test_next_replacedSlot_usesTheNewExerciseInEveryWeek() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let first = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let order = try XCTUnwrap(item(first, p.x)).order
        complete(first, item: try XCTUnwrap(item(first, p.x)), load: 135)       // week 1 keeps X as history
        try ctx.save()
        let now = first.date.addingTimeInterval(3600)
        try Service.apply(plan(block, ctx, p, now: now), in: ctx)

        let result = nextPlan(block, ctx, now: now)
        let days = result.sessions.filter { $0.dayLabel == p.day }
        XCTAssertEqual(days.count, 12)
        for s in days {
            XCTAssertNil(s.items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) },
                         "week \(s.weekIndex) still has X")
            XCTAssertEqual(s.items.first { $0.order == order }?.exerciseId, p.y, "week \(s.weekIndex)")
        }
    }

    func test_next_swappedThenReplaced_endsOnTheLastExercise() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let used = Set(block.sessions.flatMap(\.items).map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) })
        let z = try XCTUnwrap(ExerciseCatalog.all.first {
            !used.contains($0.id) && $0.id != p.y && !ExerciseCatalog.isBodyweight(exerciseId: $0.id)
        }).id
        let now = date(2026, 9, 24)
        try Service.apply(plan(block, ctx, p, now: now), in: ctx)
        try Service.apply(Service.planReplace(meso: block, dayLabel: p.day, from: p.y, to: z, scope: .allRemaining, context: ctx, now: now), in: ctx)

        let result = nextPlan(block, ctx, now: now)
        for s in result.sessions.filter({ $0.dayLabel == p.day }) {
            let ids = s.items.map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) }
            XCTAssertTrue(ids.contains(ExerciseCatalog.canonicalExerciseId(for: z)), "week \(s.weekIndex)")
            XCTAssertFalse(ids.contains(ExerciseCatalog.canonicalExerciseId(for: p.x)))
            XCTAssertFalse(ids.contains(ExerciseCatalog.canonicalExerciseId(for: p.y)))
        }
    }

    func test_next_insertedDeloadWeek_isExcluded_andWeeksStayContiguous() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let clean = nextPlan(block, ctx)
        let insert = Service.planInsertDeloadWeek(meso: block, context: ctx, now: nextNow, week: 6)
        XCTAssertNil(insert.refusal)
        try Service.insertDeloadWeek(insert, in: ctx)
        XCTAssertEqual(block.totalWeeks, 13)

        let result = nextPlan(block, ctx)
        XCTAssertTrue(result.refusals.isEmpty, "\(result.refusals)")
        XCTAssertEqual(result.weeks, 12)
        XCTAssertEqual(result.sessions.count, 72)
        XCTAssertEqual(result.sessions.map(\.letter), clean.sessions.map(\.letter))
        XCTAssertFalse(result.sessions.contains { $0.templateSession.insertedDeload == true })
        XCTAssertFalse(result.sessions.contains { $0.letter == "deload" })
        XCTAssertEqual(result.sessions.map(\.weekIndex), clean.sessions.map(\.weekIndex))
        XCTAssertEqual(result.sessions.map(\.programIndex), Array(1...72))
        XCTAssertEqual(result.sessionsToDelete.count, 78, "the old meso's inserted week is removed with the rest")
    }

    /// CHANGED by B7 (prescribed set count): this used to pin that an earned in-session extra set was copied
    /// into the same week of the next meso. The clone now reads the PRESCRIBED count, so Add Set -- which only
    /// changes what that session ran -- is not carried; a deliberate prescription edit is (next test).
    func test_next_earnedExtraSet_isNotCopiedIntoTheNextMeso() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let w5 = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day && $0.weekIndex == 5 })
        let it = try XCTUnwrap(item(w5, p.x))
        let base = it.targetSets
        it.targetSets = base + 1
        try ctx.save()

        let result = nextPlan(block, ctx)
        func sets(_ week: Int) -> Int? {
            result.sessions.first { $0.dayLabel == p.day && $0.weekIndex == week }?
                .items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) }?.targetSets
        }
        XCTAssertEqual(sets(5), base, "an in-session Add Set is not the prescription")
        XCTAssertEqual(sets(11), try XCTUnwrap(item(try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day && $0.weekIndex == 11 }), p.x)).targetSets,
                       "the other B weeks keep their own count")
        let planned = try XCTUnwrap(result.sessions.first { $0.dayLabel == p.day && $0.weekIndex == 5 }?.items.first { $0.order == it.order })
        XCTAssertEqual(planned.plannedReps.count, base)
    }

    /// A deliberate prescription edit of one week (Change prescription / Program tab) IS copied into the same week.
    func test_next_prescriptionEditOfOneWeek_isCopiedIntoTheSameWeekOnly() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let w5 = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day && $0.weekIndex == 5 })
        let it = try XCTUnwrap(item(w5, p.x))
        let base = it.targetSets
        it.setPrescribedSets(base + 1)
        try ctx.save()
        let result = nextPlan(block, ctx)
        func sets(_ week: Int) -> Int? {
            result.sessions.first { $0.dayLabel == p.day && $0.weekIndex == week }?
                .items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) }?.targetSets
        }
        XCTAssertEqual(sets(5), base + 1)
        let planned = try XCTUnwrap(result.sessions.first { $0.dayLabel == p.day && $0.weekIndex == 5 }?.items.first { $0.order == it.order })
        XCTAssertGreaterThanOrEqual(planned.setMax ?? 0, base + 1)
        XCTAssertEqual(planned.plannedReps.count, base + 1)
    }

    func test_next_handAddedNilWaveLift_isStampedWithTheWeeksLetter() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let last = try XCTUnwrap(sessions(block).last { $0.dayLabel == p.day })     // week 12, letter c
        let added = SessionItem(order: 99, exerciseId: p.y, targetReps: 10, targetSets: 3, targetRIR: 2, suggestedLoad: 0)
        XCTAssertNil(added.waveRaw)
        last.items.append(added)
        try ctx.save()

        let result = nextPlan(block, ctx)
        for s in result.sessions.filter({ $0.dayLabel == p.day }) {
            let found = s.items.first { $0.order == 99 }
            if s.letter == "c" {
                XCTAssertEqual(found?.exerciseId, p.y, "week \(s.weekIndex)")
                XCTAssertEqual(found?.waveRaw, "c")
            } else {
                XCTAssertNil(found, "only the C template holds the lift")
            }
        }
    }

    func test_next_dayCounts_2_3_4_6_andWeekdayPatterns() throws {
        let cases: [(ProgramTemplate, [Int])] = [
            (FullBody2DayTemplate.template, [2, 5]),
            (PPL3WeekTemplate.template, [3, 5, 7]),
            (UpperLower4DayTemplate.template, [2, 3, 5, 6]),
            (Hybrid5DayTemplate.template, [2, 3, 4, 5, 6]),
            (DUP10WeekTemplate.template, [1, 2, 3, 4, 6, 7]),
        ]
        for (template, weekdays) in cases {
            let (ctx, block) = try makeTemplateBlock(template, weekdays: weekdays, start: date(2026, 9, 21))
            let old = sessions(block)
            let result = nextPlan(block, ctx)
            XCTAssertTrue(result.refusals.isEmpty, "\(template.name): \(result.refusals)")
            XCTAssertEqual(result.weeks, template.totalWeeks, template.name)
            XCTAssertEqual(result.sessions.count, weekdays.count * template.totalWeeks, template.name)
            XCTAssertEqual(result.sessions.map(\.programIndex), Array(1...result.sessions.count), template.name)
            XCTAssertEqual(Set(result.sessions.map { weekday($0.date) }), Set(weekdays), template.name)
            for s in result.sessions {
                let o = try XCTUnwrap(old.first { $0.dayLabel == s.dayLabel })
                XCTAssertEqual(weekday(s.date), weekday(o.date), "\(template.name) \(s.dayLabel ?? "")")
            }
            XCTAssertEqual(Dictionary(grouping: result.sessions, by: \.weekIndex).values.map(\.count), Array(repeating: weekdays.count, count: template.totalWeeks), template.name)
            // The week starts on the old first day's weekday.
            XCTAssertEqual(weekday(try XCTUnwrap(result.sessions.first).date), weekday(try XCTUnwrap(old.first).date), template.name)
        }
    }

    func test_next_oneOffWeekdayAnomaly_doesNotMoveTheDayType() throws {
        let (ctx, block) = try makeTemplateBlock(PPL3WeekTemplate.template, weekdays: [2, 4, 6], start: date(2026, 9, 21))
        let old = sessions(block)
        let moved = try XCTUnwrap(old.first { $0.weekIndex == 4 && $0.dayLabel == old[0].dayLabel })
        moved.date = Calendar.current.date(byAdding: .day, value: 1, to: moved.date)!       // one Tuesday instead of Monday
        // With its rest pattern stored, the block starts on the chosen day.
        XCTAssertEqual(nextPlan(block, ctx, start: date(2026, 12, 15)).sessions.prefix(4).map(\.date), [15, 17, 19, 22].map { date(2026, 12, $0) })
        block.dayGaps = nil
        try ctx.save()
        let result = nextPlan(block, ctx, start: date(2026, 12, 15))                          // a Tuesday
        let first = try XCTUnwrap(result.sessions.first)
        XCTAssertEqual(first.dayLabel, old[0].dayLabel)
        XCTAssertEqual(weekday(first.date), 2, "the usual weekday wins")
        XCTAssertGreaterThanOrEqual(first.date, date(2026, 12, 15))
        XCTAssertEqual(first.date, date(2026, 12, 21), "next Monday on/after the chosen start")
    }

    /// A 4-week, 2-day maintenance block (deload wave on every item, no letters), planned from Mon Oct 5 2026.
    private func makeMaintenanceMeso() throws -> (ModelContext, MesoBlock, [Session]) {
        let c = try ModelContainer(for: Schema([Session.self, SessionItem.self, SetLog.self, MesoBlock.self,
                                                UserProfile.self, User.self, CustomExercise.self, AppState.self]),
                                   configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = c
        let ctx = ModelContext(c)
        ctx.insert(User(units: .lb, progressionEnabled: true))
        let meso = MesoBlock(name: "Maintenance Block", startDate: date(2026, 10, 5), status: .active, totalWeeks: 4, isMaintenance: true)
        ctx.insert(meso)
        var made: [Session] = []
        for w in 1...4 {
            for (n, label) in ["Day A", "Day B"].enumerated() {
                let roster = [(exerciseId: "bench_press", name: "Bench Press" as String?, order: 1),
                              (exerciseId: "barbell_row", name: "Row" as String?, order: 2)]
                let s = Session(date: date(2026, 10, 5 + (w - 1) * 7 + n * 3), status: .planned, weekIndex: w, dayLabel: label,
                                items: MaintenanceProgramSeeder.applyMaintenancePrescription(to: roster))
                s.meso = meso; s.programIndex = (w - 1) * 2 + n + 1
                ctx.insert(s); made.append(s)
            }
        }
        try ctx.save()
        return (ctx, meso, made)
    }

    func test_next_maintenanceBlock_nonWave_chronologicalPerDayType() throws {
        let (ctx, meso, made) = try makeMaintenanceMeso()
        made.first { $0.weekIndex == 3 && $0.dayLabel == "Day A" }!.items.first { $0.order == 1 }!.setPrescribedSets(3)
        try ctx.save()

        let result = Service.planNextMeso(meso: meso, name: "M2", endOldMesoNow: true, context: ctx, now: date(2026, 10, 1))
        XCTAssertTrue(result.refusals.isEmpty, "\(result.refusals)")
        XCTAssertEqual(result.sessions.count, 8)
        XCTAssertTrue(result.isMaintenance)
        XCTAssertEqual(Set(result.sessions.map(\.letter)), [""])
        for s in result.sessions {
            XCTAssertEqual(s.items.map(\.waveRaw), ["deload", "deload"])
            XCTAssertEqual(s.sessionNotes, "\(s.dayLabel ?? "") · Maintenance")
        }
        XCTAssertEqual(result.sessions.first { $0.weekIndex == 3 && $0.dayLabel == "Day A" }?.items.first { $0.order == 1 }?.targetSets, 3)
        XCTAssertEqual(result.sessions.first { $0.weekIndex == 2 && $0.dayLabel == "Day A" }?.items.first { $0.order == 1 }?.targetSets, 2)
        XCTAssertEqual(weekday(try XCTUnwrap(result.sessions.first).date), weekday(made[0].date))
    }

    func test_next_seeds_comeFromThePeakOfTheOldMeso() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let first = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let it = try XCTUnwrap(item(first, p.x))
        complete(first, item: it, load: 150, reps: 6)
        try ctx.save()
        let now = first.date.addingTimeInterval(86400 * 2)

        let result = nextPlan(block, ctx, now: now)
        XCTAssertEqual(result.refusals, [], "\(result.refusals)")
        let planned = try XCTUnwrap(result.sessions.first { $0.dayLabel == p.day && $0.weekIndex == 1 }?
            .items.first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) })
        let set = E1RMCalculator.e1RM(load: 150, reps: 6, rir: OpeningLoad.rirUsed(logged: 2, target: it.targetRIR, isCompound: RIREntry.isCompound(p.x), effortOff: false, ratingsAllZero: false).rir)
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: first.date), to: result.startDate).day
        XCTAssertEqual(planned.seed, OpeningLoad.loadable(E1RMCalculator.load(for: set, reps: planned.targetReps, targetRIR: planned.targetRIR) * OpeningLoad.timeFactor(daysSinceLastSet: days),
                                                          step: 2.5, unit: .lb, base: 0, cap: nil), "one session: no verdict, so only the time off cuts it")
        XCTAssertEqual(planned.seedSource, .peak)
        XCTAssertGreaterThan(planned.seed, 0)
        let todayStart = Calendar.current.startOfDay(for: now)
        XCTAssertEqual(result.sessionsToDelete.count, sessions(block).filter { $0.status == .planned && $0.date >= todayStart }.count,
                       "completed and already-passed sessions stay")
        XCTAssertFalse(result.sessionsToDelete.contains { $0 === first })
    }

    func test_next_refusals() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let all = sessions(block)

        // Remaining planned sessions and no "end now".
        let keep = nextPlan(block, ctx, end: false)
        XCTAssertTrue(keep.refusals.contains(.oldMesoHasRemainingSessions))
        XCTAssertEqual(keep.remainingOldSessions.count, 72)

        // Start before today.
        let past = nextPlan(block, ctx, start: date(2026, 9, 1))
        XCTAssertTrue(past.refusals.contains(.startInPast))

        // Anything in progress.
        all[3].status = .inProgress
        XCTAssertTrue(nextPlan(block, ctx).refusals.contains(.sessionInProgress))
        all[3].status = .planned

        // Something logged on a remaining planned session cannot be removed.
        all[4].items.first!.actualReps = [5]; all[4].items.first!.actualLoads = [100]
        XCTAssertTrue(nextPlan(block, ctx).refusals.contains(.remainingSessionHasLoggedData))
        all[4].items.first!.actualReps = []; all[4].items.first!.actualLoads = []

        // Collision with a session of ANOTHER meso on a day the new meso needs.
        let ok = nextPlan(block, ctx)
        XCTAssertTrue(ok.refusals.isEmpty)
        let day = Calendar.current.startOfDay(for: try XCTUnwrap(ok.sessions[10]).date)
        let other = MesoBlock(name: "Other", startDate: day, status: .archived, totalWeeks: 1)
        ctx.insert(other)
        let intruder = Session(date: day.addingTimeInterval(3600 * 7), status: .planned, weekIndex: 1, dayLabel: "X", items: [])
        intruder.meso = other
        ctx.insert(intruder)
        try ctx.save()
        let blocked = nextPlan(block, ctx)
        XCTAssertTrue(blocked.refusals.contains(.dateCollision))
        XCTAssertEqual(blocked.collisions.count, 1)
        XCTAssertTrue(blocked.collisions.first?.occupant === intruder)
        XCTAssertFalse(blocked.isApplicable)

        // Nothing to copy.
        let empty = MesoBlock(name: "Empty", startDate: date(2026, 12, 1), status: .active)
        ctx.insert(empty)
        XCTAssertEqual(Service.planNextMeso(meso: empty, name: "n", endOldMesoNow: true, context: ctx, now: nextNow).refusals, [.nothingToCopy])
    }

    // MARK: - Start next meso: apply (M3)

    private let lifecycleKeys = ["meso.scheduledStartDateEpoch", "meso.activeStartDateEpoch", "meso.promptSnoozeEpoch",
                                "meso.anchorDate", "meso.anchorDayNumber"]

    /// Runs `body` with the lifecycle defaults saved and restored (the apply moves them).
    private func withLifecycleDefaults(_ body: () throws -> Void) rethrows {
        let d = UserDefaults.standard
        let saved = lifecycleKeys.map { ($0, d.object(forKey: $0)) }
        defer { for (k, v) in saved { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } } }
        try body()
    }

    /// The snapshot lines of every completed session in `snap` (its S| line and the item lines under it).
    private func completedBlocks(_ snap: [String]) -> [[String]] {
        var blocks: [[String]] = []
        var current: [String] = []
        var inCompleted = false
        for line in snap {
            if line.hasPrefix("S|") {
                if inCompleted { blocks.append(current) }
                current = [line]
                inCompleted = line.split(separator: "|", omittingEmptySubsequences: false)[2] == "completed"
            } else { current.append(line) }
        }
        if inCompleted { blocks.append(current) }
        return blocks
    }

    private func blocksOf(_ ctx: ModelContext) throws -> [MesoBlock] {
        try ctx.fetch(FetchDescriptor<MesoBlock>())
    }

    func test_nextApply_createsTheMeso_archivesTheOld_keepsHistory_andMovesTheLifecycleAfterSave() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            let p = try pick(block)
            let first = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
            let it = try XCTUnwrap(item(first, p.x))
            complete(first, item: it, load: 150, reps: 6)
            try ctx.save()
            let now = first.date.addingTimeInterval(3600)
            MesoLifecycle.scheduleNextMeso(on: date(2026, 12, 14))
            let before = try fullSnapshot(ctx)

            let planned = nextPlan(block, ctx, now: now)
            XCTAssertTrue(planned.isApplicable, "\(planned.refusals)")
            let result = try Service.startNextMeso(planned, in: ctx)

            XCTAssertEqual(result.sessionsCreated, 72)
            XCTAssertEqual(result.sessionsDeleted, planned.sessionsToDelete.count)
            let blocks = try blocksOf(ctx)
            XCTAssertEqual(blocks.count, 2)
            XCTAssertEqual(block.status, .archived)
            let new = result.meso
            XCTAssertEqual(new.status, .active)
            XCTAssertEqual(blocks.filter { $0.status == .active }.count, 1)
            XCTAssertEqual(new.name, "Next")
            XCTAssertEqual(new.totalWeeks, 12)
            XCTAssertFalse(new.isMaintenance)
            XCTAssertEqual(new.sessions.count, 72)
            // Old meso: only completed and already-passed sessions remain, byte-identical.
            XCTAssertTrue(block.sessions.allSatisfy { $0.status == .completed || $0.date < Calendar.current.startOfDay(for: now) })
            let after = try fullSnapshot(ctx)
            for done in completedBlocks(before) {
                let at = try XCTUnwrap(after.firstIndex(of: done[0]))
                XCTAssertEqual(Array(after[at..<(at + done.count)]), done)
            }
            // The new items: clean, seeded from the peak, wave stamped, no state carried.
            for s in new.sessions {
                XCTAssertEqual(s.status, .planned)
                XCTAssertNotEqual(s.insertedDeload, true)
                for i in s.items {
                    XCTAssertFalse(i.planEdited)
                    XCTAssertFalse(SessionEditSafety.hasLoggedData(i))
                    XCTAssertEqual(i.plannedLoadsBySet, Array(repeating: i.suggestedLoad, count: i.targetSets))
                }
            }
            let seeded = try XCTUnwrap(new.sessions.first { $0.dayLabel == p.day && $0.weekIndex == 1 }?.items.first { $0.exerciseId == p.x })
            XCTAssertGreaterThan(seeded.suggestedLoad, 0)
            // Lifecycle moved only now.
            XCTAssertNil(MesoLifecycle.scheduledStartDate)
            XCTAssertEqual(Calendar.current.startOfDay(for: MesoLifecycle.activeStartDate), planned.startDate)
            XCTAssertEqual(AppStateBridge.shared(in: ctx).activeMesoStartDate, planned.startDate)
            XCTAssertNil(AppStateBridge.shared(in: ctx).scheduledNextMesoStartDate)
        }
    }

    func test_nextApply_replacedExerciseCuesAndSets_surviveIntoTheNewMeso() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            let p = try pick(block)
            let now = date(2026, 9, 24)
            try Service.apply(plan(block, ctx, p, now: now), in: ctx)
            let lastOfDay = try XCTUnwrap(sessions(block).last { $0.dayLabel == p.day })
            let y = try XCTUnwrap(item(lastOfDay, p.y))
            y.prescriptionNotes = "tempo 3-1-1"; y.intensifierNotes = nil
            try ctx.save()

            let result = try Service.startNextMeso(nextPlan(block, ctx, now: now), in: ctx)
            XCTAssertEqual(result.meso.previousMesoId, block.id, "the new block remembers the block it was started from")
            for s in result.meso.sessions where s.dayLabel == p.day && s.items.contains(where: { $0.exerciseId == p.y }) {
                let i = try XCTUnwrap(s.items.first { $0.exerciseId == p.y })
                if s.weekIndex == 12 { XCTAssertEqual(i.executionNoteText, "tempo 3-1-1") }
            }
            XCTAssertTrue(result.meso.sessions.filter { $0.dayLabel == p.day }.allSatisfy { s in
                s.items.contains { $0.exerciseId == p.y } && !s.items.contains { $0.exerciseId == p.x }
            })
        }
    }

    func test_nextApply_endOldMesoFalse_whenTheOldMesoIsFinished_deletesNothing() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            for s in block.sessions { s.status = .completed }
            try ctx.save()
            let before = try fullSnapshot(ctx)
            let now = try XCTUnwrap(Service.defaultNextMesoStart(for: block))      // the day after the last session
            let planned = nextPlan(block, ctx, end: false, now: now)
            XCTAssertTrue(planned.isApplicable, "\(planned.refusals)")
            XCTAssertTrue(planned.sessionsToDelete.isEmpty)
            let result = try Service.startNextMeso(planned, in: ctx)
            XCTAssertEqual(result.sessionsDeleted, 0)
            XCTAssertEqual(block.status, .archived)
            XCTAssertEqual(block.sessions.count, 72)
            let after = try fullSnapshot(ctx)
            XCTAssertEqual(Array(after.prefix(before.count)).count, before.count)
            XCTAssertTrue(Set(before).isSubset(of: Set(after)), "every old session line is untouched")
        }
    }

    func test_nextApply_staleRefusedAndHookedFailures_leaveEverythingAsItWas() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            MesoLifecycle.scheduleNextMeso(on: date(2026, 12, 14))
            let scheduled = MesoLifecycle.scheduledStartDate
            let before = try fullSnapshot(ctx)
            func untouched(_ what: String) throws {
                XCTAssertEqual(try fullSnapshot(ctx), before, what)
                let blocks = try blocksOf(ctx)
                XCTAssertEqual(blocks.count, 1, what)
                XCTAssertEqual(block.status, .active, what)
                XCTAssertEqual(MesoLifecycle.scheduledStartDate, scheduled, what)
            }

            let planned = nextPlan(block, ctx)
            XCTAssertThrowsError(try Service.startNextMeso(planned, in: ctx, hooks: .init(forceVerificationFailure: true))) {
                guard case Service.NextMesoError.verificationFailed(let problems) = $0 else { return XCTFail("\($0)") }
                XCTAssertEqual(problems, ["forced verification failure (test hook)"], "a clean apply has no other problems")
            }
            try untouched("verification failure")
            XCTAssertThrowsError(try Service.startNextMeso(planned, in: ctx, hooks: .init(forceSaveFailure: true))) {
                guard case Service.NextMesoError.saveFailed = $0 else { return XCTFail("\($0)") }
            }
            try untouched("save failure")

            // A plan with refusals does not apply.
            let refused = nextPlan(block, ctx, end: false)
            XCTAssertThrowsError(try Service.startNextMeso(refused, in: ctx)) {
                guard case Service.NextMesoError.refused(let r) = $0 else { return XCTFail("\($0)") }
                XCTAssertTrue(r.contains(.oldMesoHasRemainingSessions))
            }
            try untouched("refused")

            // The old meso moved under the plan: its template changed.
            let it = try XCTUnwrap(sessions(block).last!.items.first)
            let n0 = it.targetSets
            it.setPrescribedSets(n0 + 1)
            XCTAssertThrowsError(try Service.startNextMeso(planned, in: ctx)) {
                XCTAssertEqual($0 as? Service.NextMesoError, .planStale)
            }
            it.setPrescribedSets(n0)
            try untouched("stale")
            // ... and the same plan still applies once the state matches again.
            XCTAssertNoThrow(try Service.startNextMeso(planned, in: ctx))
        }
    }

    func test_nextApply_afterAnInsertedDeload_theNewMesoHasNone() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            try Service.insertDeloadWeek(Service.planInsertDeloadWeek(meso: block, context: ctx, now: nextNow, week: 4), in: ctx)
            let result = try Service.startNextMeso(nextPlan(block, ctx), in: ctx)
            XCTAssertEqual(result.meso.sessions.count, 72)
            XCTAssertFalse(result.meso.sessions.contains { $0.insertedDeload == true })
            XCTAssertEqual(result.meso.totalWeeks, 12)
            XCTAssertEqual(Set(result.meso.sessions.map(\.weekIndex)), Set(1...12))
        }
    }

    func test_nextApply_maintenanceBlock_staysMaintenance_andChainsChronologically() throws {
        try withLifecycleDefaults {
            let (ctx, meso, _) = try makeMaintenanceMeso()
            let planned = Service.planNextMeso(meso: meso, name: "Maint 2", endOldMesoNow: true, context: ctx, now: date(2026, 10, 1))
            let result = try Service.startNextMeso(planned, in: ctx)
            XCTAssertTrue(result.meso.isMaintenance)
            XCTAssertEqual(result.meso.sessions.count, 8)
            XCTAssertEqual(meso.status, .archived)
            // Maintenance items carry the deload wave, so the chain is: same day type, next week.
            let sorted = result.meso.sessions.sorted { $0.date < $1.date }
            let all = try ctx.fetch(FetchDescriptor<Session>())
            for (idx, s) in sorted.enumerated() {
                let a = try XCTUnwrap(s.items.first { $0.exerciseId == "bench_press" })
                let expected = sorted[(idx + 1)...].lazy.filter { $0.dayLabel == s.dayLabel }
                    .compactMap { $0.items.first { $0.exerciseId == "bench_press" } }.first
                let resolved = PlanMemoryEngine.nextTargetItem(for: a, after: s, in: all)
                XCTAssertTrue(resolved === expected, "\(s.dayLabel ?? "") wk\(s.weekIndex)")
                XCTAssertEqual(expected == nil, s.weekIndex == 4)
            }
        }
    }

    func test_nextApply_canBeRepeated_theCopyOfACopyHasTheSameShape() throws {
        try withLifecycleDefaults {
            let (ctx, block) = try makeBlock(convert12: true)
            let firstPlan = nextPlan(block, ctx)
            let first = try Service.startNextMeso(firstPlan, in: ctx)
            let again = Service.planNextMeso(meso: first.meso, name: "Third", endOldMesoNow: true, context: ctx, now: nextNow)
            XCTAssertTrue(again.refusals.isEmpty, "\(again.refusals)")
            func shape(_ sessions: [Service.NextMesoSession]) -> [String] {
                sessions.map { "\($0.weekIndex)|\($0.dayLabel ?? "")|\($0.letter)|" + $0.items.map { "\($0.order):\($0.exerciseId):\($0.targetSets):\($0.prescription)" }.joined(separator: ",") }
            }
            XCTAssertEqual(shape(again.sessions), shape(firstPlan.sessions))
            XCTAssertEqual(again.sessions.map { Calendar.current.component(.weekday, from: $0.date) },
                           firstPlan.sessions.map { Calendar.current.component(.weekday, from: $0.date) })
            XCTAssertEqual(again.sessions.count, 72)
        }
    }

    // MARK: - Top set

    /// The next meso inherits a lift's top set (roles, spec) from its latest week, with the top load seeded separately.
    func test_next_inheritsTheTopSet_andSeedsTheTopLoadAtTopReps() throws {
        let (ctx, block) = try makeBlock()
        let p = try pick(block)
        let all = sessions(block)
        for s in all {
            guard let it = item(s, p.x), s.dayLabel == p.day else { continue }
            let n = it.targetSets
            it.setRolesBySet = SessionItem.roles(backOffs: n, tops: 1)
            it.topRepMin = 4; it.topRepMax = 6; it.topRIR = 2
            it.plannedLoadsBySet = Array(it.plannedLoadsBySet.prefix(n)) + [0]
            it.plannedRepsBySet = Array(it.plannedRepsBySet.prefix(n)) + [4]
            it.plannedRIRsBySet = Array(it.plannedRIRsBySet.prefix(n)) + [2]
        }
        // History: the lift was done at 200 x 8 and a heavier 4-rep top.
        let done = try XCTUnwrap(all.first { $0.dayLabel == p.day })
        let doneItem = try XCTUnwrap(item(done, p.x))
        let n = doneItem.targetSets
        doneItem.actualLoads = Array(repeating: 200, count: n) + [260]
        doneItem.actualReps = Array(repeating: 8, count: n) + [4]
        doneItem.actualRIRs = Array(repeating: 2, count: n + 1)
        done.status = .completed
        try ctx.save()

        let plan = nextPlan(block, ctx)
        XCTAssertTrue(plan.isApplicable, "\(plan.refusals)")
        let planned = plan.sessions.flatMap(\.items).filter { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) }
        XCTAssertFalse(planned.isEmpty)
        for ip in planned {
            XCTAssertEqual(ip.topCount, 1)
            XCTAssertEqual([ip.topRepMin, ip.topRepMax, ip.topRIR], [4, 6, 2])
            XCTAssertEqual(ip.plannedReps.count, ip.targetSets + 1)
            XCTAssertEqual(ip.plannedReps.last, 4)
            XCTAssertTrue(ip.prescription.contains(" top + "), ip.prescription)
            XCTAssertGreaterThan(ip.topSeed, ip.seed, "the top seed reads the heavy 4-rep set; the back-off seed reads the 8s")
        }
        let result = try Service.startNextMeso(plan, in: ctx)
        _ = result
        let created = try ctx.fetch(FetchDescriptor<Session>()).filter { $0.meso?.name == "Next" }
        let items = created.flatMap(\.items).filter { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) }
        XCTAssertFalse(items.isEmpty)
        for i in items {
            XCTAssertEqual(i.setRolesBySet, SessionItem.roles(backOffs: i.targetSets, tops: 1))
            XCTAssertEqual(i.plannedLoadsBySet.count, i.targetSets + 1)
            XCTAssertGreaterThan(i.plannedLoadsBySet.last ?? 0, i.suggestedLoad)
            XCTAssertTrue(i.plannedLoadsBySet.dropLast().allSatisfy { $0 == i.suggestedLoad })
        }
    }

    // MARK: - Prescribed set count survives in-session Add Set

    private func planned(_ plan: Service.NextMesoPlan, week: Int, day: String, x: String) -> Service.NextMesoItem? {
        plan.sessions.first { $0.weekIndex == week && $0.dayLabel == day }?.items
            .first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: x) }
    }

    /// Add Set on a completed session changes `targetSets` only; the clone keeps the prescribed count.
    func test_next_clone_usesPrescribedSets_notTheAddSetInflation() throws {
        let (ctx, block) = try makeBlock()
        let p = try pick(block)
        let done = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let it = try XCTUnwrap(item(done, p.x))
        let n = it.targetSets
        XCTAssertEqual(it.prescribedSets, n, "a seeded item is born prescribed")
        it.targetSets = n + 1                   // what the logger's persist() does on Add Set
        complete(done, item: it, load: 200)
        try ctx.save()
        XCTAssertEqual(it.prescribedSets, n, "Add Set never touches prescribedSets")
        let plan = nextPlan(block, ctx)
        XCTAssertEqual(planned(plan, week: done.weekIndex, day: p.day, x: p.x)?.targetSets, n)
    }

    /// Old data (no key anywhere) keeps today's behavior: the clone reads targetSets.
    func test_next_clone_oldDataWithoutTheKey_keepsTodaysBehavior() throws {
        let (ctx, block) = try makeBlock()
        let p = try pick(block)
        for s in block.sessions { for i in s.items { i.prescribedSets = nil } }
        let done = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let it = try XCTUnwrap(item(done, p.x))
        let n = it.targetSets
        it.targetSets = n + 1
        complete(done, item: it, load: 200)
        try ctx.save()
        XCTAssertEqual(planned(nextPlan(block, ctx), week: done.weekIndex, day: p.day, x: p.x)?.targetSets, n + 1)
    }

    /// A completed item without the key takes the nearest same-letter session that has it.
    func test_next_clone_nilPrescribedOnCompleted_fallsBackToTheSameLetterNeighbour() throws {
        let (ctx, block) = try makeBlock()
        let p = try pick(block)
        let done = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let it = try XCTUnwrap(item(done, p.x))
        let n = it.targetSets
        it.targetSets = n + 1
        it.prescribedSets = nil                  // a session logged before the key existed
        complete(done, item: it, load: 200)
        try ctx.save()
        XCTAssertEqual(planned(nextPlan(block, ctx), week: done.weekIndex, day: p.day, x: p.x)?.targetSets, n,
                       "the next same-letter session of the block carries the key")
        // A planned session without the key is already the prescription: no fallback.
        let later = try XCTUnwrap(sessions(block).last { $0.dayLabel == p.day })
        let laterItem = try XCTUnwrap(item(later, p.x))
        laterItem.prescribedSets = nil
        XCTAssertEqual(Service.prescribedSetCount(of: laterItem, in: later, among: sessions(block)), laterItem.targetSets)
    }

    // MARK: - Max load

    func test_next_seeds_areClampedToTheMax() throws {
        let (ctx, block) = try makeBlock(convert12: true)
        let p = try pick(block)
        let first = try XCTUnwrap(sessions(block).first { $0.dayLabel == p.day })
        let it = try XCTUnwrap(item(first, p.x))
        complete(first, item: it, load: 200, reps: 6)
        try ctx.save()
        let now = first.date.addingTimeInterval(86400 * 2)
        func seed(_ plan: Service.NextMesoPlan) -> Double? {
            plan.sessions.first { $0.dayLabel == p.day && $0.weekIndex == 1 }?.items
                .first { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) == ExerciseCatalog.canonicalExerciseId(for: p.x) }?.seed
        }
        let free = try XCTUnwrap(seed(nextPlan(block, ctx, now: now)))
        XCTAssertGreaterThan(free, 150)
        let profile = UserProfile(); profile.setMaxLoad(150, exerciseId: p.x); ctx.insert(profile)
        try ctx.save()
        XCTAssertEqual(try XCTUnwrap(seed(nextPlan(block, ctx, now: now))), 150)
    }
}

// MARK: - 4.4 performance-gated starts

@MainActor
final class NextMesoVerdictGateTests: XCTestCase {

    private var parked: [ModelContainer] = []

    func test_gate_mapsVerdictToTheFactorAndTheReason() {
        typealias S = SessionItemEditService
        XCTAssertEqual(S.nextMesoGate(verdict: .progressing, flatForLast: 0, fallback: 0.95).factor, 0.95)
        XCTAssertEqual(S.nextMesoGate(verdict: .progressing, flatForLast: 0, fallback: 0.95).reason, "Progressing: starting at 95% of your best.")
        let hold = S.nextMesoGate(verdict: .plateaued, flatForLast: 5, fallback: 0.95)
        XCTAssertEqual(hold.factor, 0.90)
        XCTAssertEqual(hold.reason, "Holding for 5 sessions: starting at 90% to climb past it.")
        XCTAssertEqual(S.nextMesoGate(verdict: .plateaued, flatForLast: 1, fallback: 0.95).reason, "Holding: starting at 90% to climb past it.")
        let down = S.nextMesoGate(verdict: .declining, flatForLast: 0, fallback: 0.95)
        XCTAssertEqual(down.factor, 0.85)
        XCTAssertEqual(down.reason, "Declining: starting at 85% to rebuild.")
        XCTAssertEqual(S.nextMesoGate(verdict: .insufficient, flatForLast: 0, fallback: 0.95).factor, 0.95)
        XCTAssertNil(S.nextMesoGate(verdict: .insufficient, flatForLast: 0, fallback: 0.95).reason)
        XCTAssertEqual(S.nextMesoGate(verdict: nil, flatForLast: 0, fallback: 0.95).factor, 0.95)
    }

    private typealias Svc = SessionItemEditService

    /// A block of 5 weekly sessions, the last one 12 days ago: bench flat at 200 (Holding), row climbing 100 -> 120 (Progressing), pulldown
    /// dropping from 150 (Declining), Smith press on a 42 lb bar with a top set, flat at 187 / 227. All 8 reps at RIR 2, as planned.
    private func makeOldBlock() throws -> (ModelContext, MesoBlock) {
        let c = try ModelContainer(for: AppSchema.makeSchema(), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        parked.append(c)
        let ctx = ModelContext(c)
        let cal = Calendar.current
        let profile = UserProfile(minLoadIncrement: 5); profile.setLoadBase(42, exerciseId: smith); ctx.insert(profile)
        let meso = MesoBlock(name: "Old", startDate: cal.date(byAdding: .day, value: -40, to: Date())!, status: .active, totalWeeks: 5)
        meso.createdAt = cal.date(byAdding: .day, value: -41, to: Date()); ctx.insert(meso)
        func item(_ id: String, load: Double, top: Double? = nil) -> SessionItem {
            let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, waveRaw: "a", priorityRaw: "anchor",
                                setMin: 3, setMax: 3, repMin: 6, repMax: 8, targetRIRMin: 2, targetRIRMax: 2,
                                plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [load, load, load], plannedRIRsBySet: [2, 2, 2])
            i.actualLoads = [load, load, load]; i.actualReps = [8, 8, 8]; i.actualRIRs = [2, 2, 2]
            if let top {
                i.plannedRepsBySet += [4]; i.plannedLoadsBySet += [top]; i.plannedRIRsBySet += [1]
                i.actualLoads += [top]; i.actualReps += [4]; i.actualRIRs += [1]
                i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1); i.topRepMin = 4; i.topRepMax = 4; i.topRIR = 1
            }
            return i
        }
        for w in 0..<5 {
            let items = [item("bench_press", load: 200), item("seated_cable_row", load: 100 + Double(w) * 5), item("wide_grip_pulldown", load: 150 - Double(w) * 5),
                         item(smith, load: 187, top: 227)]
            for (n, i) in items.enumerated() { i.order = n + 1 }
            let s = Session(date: cal.date(byAdding: .day, value: w * 7 - 40, to: cal.startOfDay(for: Date()))!, status: .completed, weekIndex: w + 1, dayLabel: "Upper A", items: items)
            s.meso = meso; meso.sessions.append(s); ctx.insert(s)
        }
        try ctx.save()
        return (ctx, meso)
    }
    private let smith = "seated_smith_machine_shoulder_press"

    private func plan(_ ctx: ModelContext, _ meso: MesoBlock, startsIn days: Int) -> Svc.NextMesoPlan {
        let cal = Calendar.current
        return Svc.planNextMeso(meso: meso, name: "Next", startDate: cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: Date()))!, endOldMesoNow: true, context: ctx)
    }
    private func item(_ plan: Svc.NextMesoPlan, _ id: String) throws -> Svc.NextMesoItem {
        try XCTUnwrap(plan.sessions.first?.items.first { $0.exerciseId == id })
    }

    func test_theSeedFollowsTheVerdict_andThePreviewSaysWhy() throws {
        let (ctx, meso) = try makeOldBlock()
        let p = plan(ctx, meso, startsIn: 1)          // 13 days after the last session: no time cut
        let bench = try item(p, "bench_press"), row = try item(p, "seated_cable_row"), pull = try item(p, "wide_grip_pulldown")
        XCTAssertEqual([bench.seed, row.seed, pull.seed], [190, 110, 125], "200 x 0.95, 120 x 0.95 = 114, 150 x 0.85 = 127.5, down to a 5 lb step")
        XCTAssertEqual([bench.seedFactor, row.seedFactor, pull.seedFactor], [0.95, 0.95, 0.85])
        XCTAssertEqual(StartNextMesoModel.sourceText(bench), "Holding for 5 sessions: starting at 95% of your best.")
        XCTAssertEqual(StartNextMesoModel.sourceText(row), "Progressing: starting at 95% of your best.")
        XCTAssertEqual(StartNextMesoModel.sourceText(pull), "Declining: starting at 85% of your best.")
        XCTAssertTrue(p.previewLines().contains { $0.contains("Holding for 5 sessions") })
    }

    func test_timeOff_cutsTheSeed_andThePreviewSaysSo() throws {
        let (ctx, meso) = try makeOldBlock()
        let three = plan(ctx, meso, startsIn: 8), six = plan(ctx, meso, startsIn: 30)
        XCTAssertEqual(try item(three, "bench_press").seed, 180, "200 x 0.95 x 0.95 = 180.5")
        XCTAssertEqual(try item(six, "bench_press").seed, 170, "200 x 0.95 x 0.90 = 171")
        XCTAssertEqual(StartNextMesoModel.sourceText(try item(three, "bench_press")), "Holding for 5 sessions, 20 days since you trained it: starting at 90% of your best.")
        XCTAssertEqual(StartNextMesoModel.sourceText(try item(six, "seated_cable_row")), "Progressing, 42 days since you trained it: starting at 86% of your best.")
    }

    /// One session only: no verdict, so nothing is cut; and a lift the old block never trained is sized from history.
    func test_noVerdict_opensAtTheBest_andHistoryNamesItsTimeOff() throws {
        let (ctx, meso) = try makeOldBlock()
        for s in meso.sessions where s.weekIndex < 5 { ctx.delete(s) }
        try ctx.save()
        let p = plan(ctx, meso, startsIn: 1), bench = try item(p, "bench_press")
        XCTAssertEqual(bench.seed, 200)
        XCTAssertEqual(StartNextMesoModel.sourceText(bench), "100% of your best")
        let other = MesoBlock(name: "Older", startDate: Date().addingTimeInterval(-90 * 86_400), status: .archived, totalWeeks: 1); ctx.insert(other)
        meso.sessions.first { $0.weekIndex == 5 }!.meso = other
        let planned = Session(date: Date().addingTimeInterval(-86_400), status: .planned, weekIndex: 1, dayLabel: "Upper A",
                              items: [SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: 0, waveRaw: "a")])
        planned.meso = meso; ctx.insert(planned)
        try ctx.save()
        XCTAssertEqual(StartNextMesoModel.sourceText(try item(plan(ctx, meso, startsIn: 1), "bench_press")), "from your history")
        let late = try item(plan(ctx, meso, startsIn: 8), "bench_press")
        XCTAssertEqual(late.seed, 190)
        XCTAssertEqual(StartNextMesoModel.sourceText(late), "20 days since you trained it: starting at 95% of your recent level.")
    }

    func test_thePreview_isWhatIsWritten_topSetsIncluded_andASmithLiftIsLoadable() throws {
        let (ctx, meso) = try makeOldBlock()
        let p = plan(ctx, meso, startsIn: 1)
        let shown = StartNextMesoModel.firstWeekRows(p).flatMap(\.items)
        let s = try item(p, smith)
        XCTAssertEqual(s.seed, 177, "187 x 0.95 = 177.7, on a 42 lb bar in 5s")
        XCTAssertEqual(s.topSeed, 212, "227 x 0.95 = 215.7")
        for load in [s.seed, s.topSeed] { XCTAssertEqual((load - 42).truncatingRemainder(dividingBy: 5), 0, accuracy: 1e-9, "\(load) can be loaded") }

        let block = try Svc.startNextMeso(p, in: ctx).meso
        let week1 = block.sessions.filter { $0.weekIndex == 1 }.sorted { $0.date < $1.date }.flatMap { $0.items.sorted { $0.order < $1.order } }
        XCTAssertEqual(week1.map { LoadFormatter(unit: .lb).text($0.suggestedLoad) }, shown.map(\.load), "the preview's loads are the ones written")
        XCTAssertEqual(week1.map(\.exerciseId), p.firstWeek.flatMap(\.items).map(\.exerciseId))
        for w in block.sessions {
            let i = try XCTUnwrap(w.items.first { $0.exerciseId == smith })
            XCTAssertEqual(i.plannedLoadsBySet, [177, 177, 177, 212])
        }
    }

    /// Out of scope of the opening-load rule: a deload week's item keeps its peak x verdict share, whatever the time off.
    func test_aDeloadWeek_keepsItsOwnRule() throws {
        let (ctx, meso) = try makeOldBlock()
        let cal = Calendar.current
        let i = SessionItem(order: 1, exerciseId: "bench_press", targetReps: 8, targetSets: 2, targetRIR: 4, suggestedLoad: 150, waveRaw: "deload")
        let d = Session(date: cal.date(byAdding: .day, value: -5, to: cal.startOfDay(for: Date()))!, status: .planned, weekIndex: 6, dayLabel: "Upper A", items: [i])
        d.meso = meso; ctx.insert(d); try ctx.save()
        for days in [1, 30] {
            let p = plan(ctx, meso, startsIn: days)
            let item = try XCTUnwrap(p.sessions.first { $0.letter == "deload" }?.items.first)
            let old = HistorySeedLoad.nextMesoSeed(for: "bench_press", goalReps: 8, targetRIR: 4, previousMeso: meso.sessions, allSessions: meso.sessions, loadIncrement: 5, isFixedLoad: false, factor: 0.90)
            XCTAssertEqual(item.seed, old.load)
            XCTAssertEqual(item.seedReason, "Holding for 5 sessions: starting at 90% to climb past it.")
        }
    }
}

// MARK: - Only the program's sessions are copied

/// "Start next meso" copies the sessions with a `programIndex`; a session the lifter added has none.
@MainActor
final class NextMesoProgramSessionsTests: XCTestCase {
    private typealias Svc = SessionItemEditService
    private var sandbox: DefaultsSandbox!
    override func setUp() { super.setUp(); sandbox = DefaultsSandbox() }
    override func tearDown() { sandbox.restore(); super.tearDown() }

    private let cal = Calendar.current
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0) -> Date { cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))! }

    private func backup(_ key: String) throws -> (ModelContext, MesoBlock) {
        guard let path = ProcessInfo.processInfo.environment[key], !path.isEmpty else { throw XCTSkip("set TEST_RUNNER_\(key)") }
        let c = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: URL(fileURLWithPath: path), modelContainer: c)
        let ctx = ModelContext(c)
        return (ctx, try XCTUnwrap(try ctx.fetch(FetchDescriptor<MesoBlock>()).first { $0.status == .active }))
    }

    /// Two weeks of Mon "Upper" / Thu "Lower" (all completed), plus a session added on the Thursday of week 2 that benched heavier.
    private func makeBlock(indexed: Bool) throws -> (ModelContext, MesoBlock) {
        let ctx = ModelContext(try BackupTestSupport.makeContainer())
        let meso = MesoBlock(id: UUID(), name: "Mine", startDate: date(2026, 9, 7), status: .active, totalWeeks: 2)
        ctx.insert(meso)
        func add(_ day: Int, week: Int, label: String?, index: Int?, _ id: String, load: Double) {
            let i = SessionItem(order: 1, exerciseId: id, targetReps: 8, targetSets: 3, targetRIR: 2, suggestedLoad: load, plannedRepsBySet: [8, 8, 8], plannedLoadsBySet: [load, load, load], plannedRIRsBySet: [2, 2, 2])
            i.actualLoads = [load, load, load]; i.actualReps = [8, 8, 8]; i.actualRIRs = [2, 2, 2]; i.isCompleted = true
            let s = Session(date: date(2026, 9, day, 18), status: .completed, weekIndex: week, dayLabel: label, items: [i], programIndex: index)
            s.meso = meso; ctx.insert(s)
        }
        add(7, week: 1, label: "Upper", index: indexed ? 1 : nil, "bench_press", load: 200)
        add(10, week: 1, label: "Lower", index: indexed ? 2 : nil, "leg_press", load: 300)
        add(14, week: 2, label: "Upper", index: indexed ? 3 : nil, "bench_press", load: 200)
        add(17, week: 2, label: "Lower", index: indexed ? 4 : nil, "leg_press", load: 300)
        add(18, week: 2, label: "Extra Session", index: nil, "bench_press", load: 240)
        try ctx.save()
        return (ctx, meso)
    }
    private func plan(_ ctx: ModelContext, _ meso: MesoBlock) -> Svc.NextMesoPlan {
        Svc.planNextMeso(meso: meso, name: "Next", startDate: date(2026, 9, 21), endOldMesoNow: false, context: ctx, now: date(2026, 9, 20, 9))
    }

    func test_anAddedSession_isNotCopied_butStillSizesTheLoads() throws {
        let (ctx, meso) = try makeBlock(indexed: true)
        let p = plan(ctx, meso)
        XCTAssertEqual(p.refusals, [])
        XCTAssertEqual(p.sessions.map { $0.dayLabel ?? "-" }, ["Upper", "Lower", "Upper", "Lower"])
        // The added session's 240 x 8 is the block's best bench set: the opening load comes from it.
        let bench = try XCTUnwrap(p.sessions.first?.items.first)
        let sizing = OpeningLoads(previous: meso, history: try ctx.fetch(FetchDescriptor<Session>()), startDate: date(2026, 9, 21), profile: nil, customExercises: [])
            .size(for: "bench_press", goalReps: 8, targetRIR: 2)
        XCTAssertEqual(sizing.sets.first?.load, 240)
        XCTAssertEqual(bench.seed, sizing.load)
        XCTAssertGreaterThan(bench.seed, 200, "above anything the program's own sessions lifted")
    }

    func test_aBlockWithNoProgramIndexAnywhere_copiesEverything() throws {
        let (ctx, meso) = try makeBlock(indexed: false)
        let p = plan(ctx, meso)
        XCTAssertEqual(p.refusals, [])
        XCTAssertEqual(p.sessions.map { $0.dayLabel ?? "-" }, ["Upper", "Lower", "Upper", "Lower", "Extra Session"])
        XCTAssertEqual(try Svc.startNextMeso(p, in: ctx).sessionsCreated, 5)
    }

    /// Ending the meso removes its sessions at once, so a later start leaves empty days: the confirmation says so.
    func test_endThisMesoNow_withALaterStart_saysNothingIsPlannedUntilThen() throws {
        let (ctx, meso) = try makeBlock(indexed: true)
        let day = date(2026, 9, 14, 20)
        let left = Session(date: date(2026, 9, 25), status: .planned, weekIndex: 3, dayLabel: "Upper", items: []); left.meso = meso; ctx.insert(left)
        func text(_ start: Date, on: Bool = true) -> String { StartNextMesoModel(meso: meso, context: ctx, now: day, startDate: start, endOldMesoNow: on).endNowText }
        let base = "\"\(meso.name)\" still has 1 planned session. Ending it removes them; finished sessions stay."
        let monday = date(2026, 9, 28).formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        XCTAssertEqual(text(date(2026, 9, 28)), base + " Nothing is planned between now and \(monday).")
        XCTAssertTrue(text(date(2026, 9, 15)).contains("Nothing is planned"), "tomorrow is after today")
        XCTAssertEqual(text(date(2026, 9, 14)), base, "starting today leaves no gap")
        XCTAssertEqual(text(date(2026, 9, 14, 23)), base, "later the same day is still today")
        XCTAssertEqual(text(date(2026, 9, 28), on: false), base, "nothing is removed while the toggle is off")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("Features/Home/StartNextMesoFlow.swift"), encoding: .utf8).contains("Text(model.endNowText)"), "the screen shows it")
    }

    /// Angela's Dec 15 backup: two added sessions shared their weekday with a program day, so every start date was refused.
    func test_angelaDec15_startsOnItsDefaultDate_with50Sessions() throws {
        let (ctx, meso) = try backup("EP_ANGELA_1215")
        XCTAssertEqual(meso.sessions.count, 52); XCTAssertEqual(meso.sessions.filter { $0.programIndex == nil }.count, 2)
        let model = StartNextMesoModel(meso: meso, context: ctx, now: date(2026, 12, 15, 20), endOldMesoNow: true)
        XCTAssertEqual(model.startDate, date(2027, 1, 29), "the day after the block's last session")
        let p = model.plan()
        XCTAssertEqual(p.refusals, [])
        XCTAssertEqual(p.sessions.count, 50); XCTAssertEqual(p.weeks, 10)
        guard case .success(let result) = model.apply(p) else { return XCTFail("not created") }
        XCTAssertEqual(result.sessionsCreated, 50)
        XCTAssertEqual(result.meso.sessions.count, 50); XCTAssertEqual(result.meso.status, .active)
        XCTAssertEqual(Set(result.meso.sessions.map { $0.dayLabel ?? "-" }), ["Upper A", "Lower A", "Upper B", "Lower B", "Lower C"])
    }

    /// Mark's Dec 18 backup has no added session: the copy is still every session of the block, one for one.
    func test_markDec18_everySessionIsCopied_oneForOne() throws {
        let (ctx, meso) = try backup("EP_FINISH_1218")
        let p = StartNextMesoModel(meso: meso, context: ctx, now: date(2026, 12, 18, 20), endOldMesoNow: true).plan()
        XCTAssertEqual(p.refusals, [])
        XCTAssertEqual(p.sessions.count, 72)
        func key(_ week: Int, _ label: String?, _ items: Int) -> String { "\(week)|\(label ?? "-")|\(items)" }
        XCTAssertEqual(p.sessions.map { key($0.weekIndex, $0.dayLabel, $0.items.count) },
                       meso.sessions.sorted { ($0.programIndex ?? 0) < ($1.programIndex ?? 0) }.map { key($0.weekIndex, $0.dayLabel, $0.items.count) })
    }
}

// MARK: - What a written opening load was sized from, stored on the item

@MainActor
final class SizedRecordTests: XCTestCase {

    private typealias Service = SessionItemEditService
    private var ctx: ModelContext!
    private let bench = "barbell_bench_press", row = "barbell_row"

    override func setUpWithError() throws {
        ctx = ModelContext(try BackupTestSupport.makeContainer())
        ctx.insert(User(units: .lb, progressionEnabled: true))
    }

    private func day(_ offset: Int) -> Date { Calendar.current.date(byAdding: .day, value: offset, to: Calendar.current.startOfDay(for: Date()))! }

    private func meso(_ name: String, _ status: MesoStatus, start: Int) -> MesoBlock {
        let m = MesoBlock(name: name, startDate: day(start), status: status, totalWeeks: 4)
        ctx.insert(m)
        return m
    }

    private func item(_ order: Int, _ id: String, load: Double = 0, reps: Int = 8) -> SessionItem {
        SessionItem(order: order, exerciseId: id, targetReps: reps, targetSets: 3, targetRIR: 2, suggestedLoad: load,
                    plannedRepsBySet: [reps, reps, reps], plannedLoadsBySet: [load, load, load], plannedRIRsBySet: [2, 2, 2])
    }

    private func logged(_ order: Int, _ id: String, load: Double, reps: Int = 8, rir: Int = 2) -> SessionItem {
        let i = item(order, id, load: load, reps: reps)
        i.actualLoads = [load, load, load]; i.actualReps = [reps, reps, reps]; i.actualRIRs = [rir, rir, rir]; i.isCompleted = true
        return i
    }

    @discardableResult
    private func session(_ m: MesoBlock, _ offset: Int, _ status: SessionStatus, _ items: [SessionItem]) -> Session {
        let s = Session(date: day(offset), status: status, weekIndex: 1, dayLabel: "Upper", items: items)
        s.meso = m
        ctx.insert(s)
        if status == .completed { s.completedAt = s.date }
        return s
    }

    /// An earlier block with bench at 150 and row at 100, both 3 x 8 at RIR 2, five days ago.
    @discardableResult
    private func history() throws -> MesoBlock {
        let old = meso("Old", .archived, start: -30)
        session(old, -5, .completed, [logged(1, bench, load: 150), logged(2, row, load: 100)])
        try ctx.save()
        return old
    }

    private func assertSized(_ i: SessionItem, _ id: String, rule: String, from load: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let record = try XCTUnwrap(i.sizedRecord, "no record", file: file, line: line)
        XCTAssertEqual(record.exerciseId, id, file: file, line: line)
        XCTAssertEqual(record.build, SizedRecord.currentBuild, file: file, line: line)
        let backOff = try XCTUnwrap(record.backOff, file: file, line: line)
        XCTAssertEqual(backOff.rule, rule, file: file, line: line)
        XCTAssertEqual(backOff.load, i.suggestedLoad, file: file, line: line)
        XCTAssertEqual(backOff.sourceDate, day(-5), file: file, line: line)
        XCTAssertEqual(backOff.sourceLoad, load, file: file, line: line)
        XCTAssertEqual(backOff.sourceReps, 8, file: file, line: line)
    }

    func test_theAnchorOfANewBlock_storesWhatItSizedFrom() throws {
        try history()
        let new = meso("New", .active, start: 1)
        let i = item(1, bench)
        session(new, 1, .planned, [i])
        ProgramGenerator.anchorLoadsForNewMeso(mesoBlock: new, context: ctx)
        XCTAssertGreaterThan(i.suggestedLoad, 0)
        try assertSized(i, bench, rule: "anchor", from: 150)
    }

    func test_theWaveSizing_storesTheSourceSetAndBothFactors_andADeloadItsRule() throws {
        let old = try history()
        let new = meso("New", .active, start: 1)
        let work = item(1, bench), light = item(1, row)
        light.waveRaw = "deload"
        session(new, 1, .planned, [work])
        session(new, 8, .planned, [light])
        PreparedProgramSeeder.sizeOpeningLoads(of: new, previous: old, context: ctx)
        try assertSized(work, bench, rule: "peak", from: 150)
        let backOff = try XCTUnwrap(work.sizedRecord?.backOff)
        XCTAssertEqual(backOff.sourceRIR, 2)
        XCTAssertEqual(backOff.timeFactor, 1)
        XCTAssertNotNil(backOff.verdictFactor)
        let deload = try XCTUnwrap(light.sizedRecord?.backOff)
        XCTAssertTrue(deload.rule.hasPrefix("deload-"), deload.rule)
        XCTAssertEqual(deload.load, light.suggestedLoad)
        XCTAssertEqual(deload.sourceLoad, 100)
        XCTAssertEqual(deload.sourceDate, day(-5))
    }

    func test_startNextMeso_storesTheRecordOnEveryLoadedItem() throws {
        let old = meso("Old", .active, start: -14)
        session(old, -5, .completed, [logged(1, bench, load: 150), logged(2, row, load: 100)])
        try ctx.save()
        let plan = Service.planNextMeso(meso: old, name: "Next", startDate: day(2), endOldMesoNow: true, context: ctx, now: day(0))
        XCTAssertTrue(plan.isApplicable, "\(plan.refusals)")
        let new = try Service.startNextMeso(plan, in: ctx).meso
        let items = new.sessions.flatMap(\.items)
        XCTAssertFalse(items.isEmpty)
        for i in items {
            try assertSized(i, ExerciseCatalog.canonicalExerciseId(for: i.exerciseId), rule: "peak",
                            from: ExerciseCatalog.canonicalExerciseId(for: i.exerciseId) == bench ? 150 : 100)
        }
    }

    func test_replace_storesTheNewLiftsSizing() throws {
        try history()
        let new = meso("New", .active, start: 1)
        let i = item(1, bench, load: 140)
        session(new, 1, .planned, [i])
        try ctx.save()
        let plan = Service.planReplace(meso: new, dayLabel: "Upper", from: bench, to: row, scope: .allRemaining, context: ctx, now: day(0))
        _ = try Service.apply(plan, in: ctx)
        XCTAssertEqual(i.exerciseId, row)
        XCTAssertEqual(i.sizedRecord?.exerciseId, row)
        let backOff = try XCTUnwrap(i.sizedRecord?.backOff)
        XCTAssertEqual(backOff.load, i.suggestedLoad)
        XCTAssertEqual(backOff.sourceDate, day(-5))
        XCTAssertEqual(backOff.sourceLoad, 100)
    }

    func test_swap_storesTheNewLiftsSizing_andASwapThatSizesNothingLeavesNone() throws {
        try history()
        let new = meso("New", .active, start: 0)
        let i = item(1, bench, load: 140)
        i.sizedRecord = SizedRecord(exerciseId: bench, backOff: SizedRecord.Row(load: 140, rule: "peak"))
        let s = session(new, 0, .planned, [i])
        try ctx.save()
        let vm = SessionScreenViewModel(session: s)
        vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == row }), context: ctx)
        vm.persist(using: ctx)
        XCTAssertEqual(i.sizedRecord?.exerciseId, row)
        XCTAssertEqual(i.sizedRecord?.backOff?.load, i.suggestedLoad)
        XCTAssertEqual(i.sizedRecord?.backOff?.sourceLoad, 100)
        vm.swapExercise(at: 0, with: try XCTUnwrap(ExerciseCatalog.all.first { $0.id == "hanging_knee_raise" }), context: ctx)
        vm.persist(using: ctx)
        XCTAssertNil(i.sizedRecord)
    }

    /// A hand edit of the load and a coach write after a finished session move the load; what was sized stays.
    func test_aLaterHandEditOrCoachWrite_leavesTheRecord() throws {
        let old = try history()
        let new = meso("New", .active, start: -2)
        let first = item(1, bench), second = item(1, bench)
        let done = session(new, -1, .planned, [first])
        session(new, 6, .planned, [second])
        PreparedProgramSeeder.sizeOpeningLoads(of: new, previous: old, context: ctx)
        let sized = try XCTUnwrap(second.sizedRecordData)
        second.suggestedLoad += 25
        second.plannedLoadsBySet = [second.suggestedLoad, second.suggestedLoad, second.suggestedLoad]
        second.planEdited = false
        let heavier = first.suggestedLoad + 40
        first.actualLoads = [heavier, heavier, heavier]; first.actualReps = [8, 8, 8]; first.actualRIRs = [3, 3, 3]; first.isCompleted = true
        done.status = .completed
        try ctx.save()
        let before = second.suggestedLoad
        PlanMemoryEngine(context: ctx).carryForwardPlans(from: done)
        XCTAssertNotEqual(second.suggestedLoad, before, "the coach write must have landed for this to prove anything")
        XCTAssertEqual(second.sizedRecordData, sized)
    }

    /// One back-off at `load` x 8 and one top set at `top` x 5, in the row order the roles give.
    private func loggedWithTop(_ order: Int, _ id: String, load: Double, top: Double) -> SessionItem {
        let i = item(order, id, load: load)
        i.setRolesBySet = SessionItem.roles(backOffs: 3, tops: 1)
        i.topRepMin = 5; i.topRepMax = 5; i.topRIR = 1
        i.plannedRepsBySet = [8, 8, 8, 5]; i.plannedLoadsBySet = [load, load, load, top]; i.plannedRIRsBySet = [2, 2, 2, 1]
        i.actualLoads = [load, load, load, top]; i.actualReps = [8, 8, 8, 5]; i.actualRIRs = [2, 2, 2, 1]; i.isCompleted = true
        return i
    }

    private func assertTop(_ i: SessionItem, from load: Double, file: StaticString = #filePath, line: UInt = #line) throws {
        let top = try XCTUnwrap(i.sizedRecord?.top, "no top row", file: file, line: line)
        XCTAssertEqual(top.load, i.plannedLoadsBySet.last, file: file, line: line)
        XCTAssertEqual(top.sourceLoad, load, file: file, line: line)
        XCTAssertEqual(top.sourceReps, 5, file: file, line: line)
        XCTAssertEqual(top.sourceDate, day(-5), file: file, line: line)
    }

    func test_startNextMeso_storesTheTopRowToo() throws {
        let old = meso("Old", .active, start: -14)
        session(old, -5, .completed, [loggedWithTop(1, bench, load: 150, top: 175)])
        try ctx.save()
        let plan = Service.planNextMeso(meso: old, name: "Next", startDate: day(2), endOldMesoNow: true, context: ctx, now: day(0))
        let items = try Service.startNextMeso(plan, in: ctx).meso.sessions.flatMap(\.items)
        XCTAssertFalse(items.isEmpty)
        for i in items { try assertTop(i, from: 175) }
    }

    func test_replace_storesTheTopRowToo() throws {
        let old = meso("Old", .archived, start: -30)
        session(old, -5, .completed, [loggedWithTop(1, row, load: 100, top: 120)])
        let new = meso("New", .active, start: 1)
        let i = loggedWithTop(1, bench, load: 140, top: 160)
        i.actualLoads = []; i.actualReps = []; i.actualRIRs = []; i.isCompleted = false
        session(new, 1, .planned, [i])
        try ctx.save()
        _ = try Service.apply(Service.planReplace(meso: new, dayLabel: "Upper", from: bench, to: row, scope: .allRemaining, context: ctx, now: day(0)), in: ctx)
        try assertTop(i, from: 120)
    }

    func test_aFailedReplace_putsTheOldRecordBack() throws {
        try history()
        let new = meso("New", .active, start: 1)
        let i = item(1, bench, load: 140)
        i.sizedRecord = SizedRecord(exerciseId: bench, backOff: SizedRecord.Row(load: 140, rule: "peak"))
        session(new, 1, .planned, [i])
        try ctx.save()
        let before = try XCTUnwrap(i.sizedRecordData)
        let plan = Service.planReplace(meso: new, dayLabel: "Upper", from: bench, to: row, scope: .allRemaining, context: ctx, now: day(0))
        XCTAssertThrowsError(try Service.apply(plan, in: ctx, hooks: Service.ApplyHooks(forceSaveFailure: true)))
        XCTAssertEqual(i.exerciseId, bench)
        XCTAssertEqual(i.sizedRecordData, before)
    }

    func test_aFailedActivation_leavesNoRecordBehind() throws {
        try history()
        let draft = meso("Draft", .draft, start: 0)
        let i = item(1, bench)
        session(draft, 0, .planned, [i])
        try ctx.save()
        struct Failed: Error {}
        let save = ScheduledBlockService.saveContext
        defer { ScheduledBlockService.saveContext = save }
        var sizedBeforeTheFailure = false
        ScheduledBlockService.saveContext = { c in
            if draft.status == .active { sizedBeforeTheFailure = i.sizedRecordData != nil; throw Failed() }
            try c.save()
        }
        XCTAssertEqual(ScheduledBlockService.activateIfDue(context: ctx, now: day(0)).outcome, .failed)
        XCTAssertTrue(sizedBeforeTheFailure, "activation must have written a record for this to prove anything")
        XCTAssertNil(i.sizedRecordData)
        XCTAssertEqual(i.suggestedLoad, 0)
    }

    func test_theMaintenanceSeedersAnchor_storesWhatItSizedFrom() throws {
        try history()
        let template = ProgramTemplate.waveless(name: "Own", totalWeeks: 4, deloadFinalWeek: false,
                                                days: [WavelessDay(title: "Upper", slots: [.defaults(exerciseId: bench, isCompound: true)])])
        try MaintenanceProgramSeeder.seedFromNewProgram(template: template, totalWeeks: 4, startDate: day(1), context: ctx)
        let items = try ctx.fetch(FetchDescriptor<MesoBlock>()).filter(\.isMaintenance).flatMap(\.sessions).flatMap(\.items)
        XCTAssertFalse(items.isEmpty)
        for i in items { try assertSized(i, bench, rule: "anchor", from: 150) }
    }

    func test_replaceInAMaintenanceBlock_storesTheRuleItUsed() throws {
        try history()
        let new = meso("Maintenance", .active, start: 1)
        new.isMaintenance = true
        let i = item(1, bench, load: 120)
        session(new, 1, .planned, [i])
        try ctx.save()
        _ = try Service.apply(Service.planReplace(meso: new, dayLabel: "Upper", from: bench, to: row, scope: .allRemaining, context: ctx, now: day(0)), in: ctx)
        let backOff = try XCTUnwrap(i.sizedRecord?.backOff)
        XCTAssertEqual(i.sizedRecord?.exerciseId, row)
        XCTAssertEqual(backOff.rule, "maintenance")
        XCTAssertEqual(backOff.load, i.suggestedLoad)
        XCTAssertEqual(backOff.sourceDate, day(-5))
        XCTAssertEqual(backOff.sourceLoad, 100)
    }

    func test_backup_carriesTheRecord_leavesItOutWhenUnset_andRoundTripsIdentically() throws {
        let old = try history()
        let new = meso("New", .active, start: 1)
        let sized = item(1, bench), unsized = item(2, "hanging_knee_raise")
        session(new, 1, .planned, [sized, unsized])
        PreparedProgramSeeder.sizeOpeningLoads(of: new, previous: old, context: ctx)
        func export(_ c: ModelContext) throws -> (URL, [[String: Any]]) {
            let url = try BackupTestSupport.exportFile(c)
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            root["exportedAt"] = nil; root["metadata"] = nil
            let sessions = try XCTUnwrap(root["sessions"] as? [[String: Any]])
            return (url, sessions.flatMap { $0["items"] as? [[String: Any]] ?? [] })
        }
        let (url, items) = try export(ctx)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(items.filter { $0["sized"] != nil }.count, 1)
        let restored = try BackupTestSupport.makeContainer()
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: restored)
        let again = ModelContext(restored)
        let back = try again.fetch(FetchDescriptor<SessionItem>()).compactMap(\.sizedRecord)
        XCTAssertEqual(back.map(\.exerciseId), [bench])
        XCTAssertEqual(back.first?.backOff?.sourceDate, day(-5))
        let (second, itemsAgain) = try export(again)
        defer { try? FileManager.default.removeItem(at: second) }
        func text(_ rows: [[String: Any]]) throws -> [String] {
            try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), as: UTF8.self) }.sorted()
        }
        XCTAssertEqual(try text(items), try text(itemsAgain))
    }
}
