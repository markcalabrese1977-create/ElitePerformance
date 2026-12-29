import Foundation
import SwiftData

/// "Restore rest days": the block's remaining sessions laid out again, in program order, with the rest pattern stored on the block
/// (`MesoBlock.dayGaps`), or with one the lifter edited, which is then stored.
///
/// - It starts on the day of the next unstarted session, or today when that day has passed: that day is the plan the lifter already has,
///   so nothing is pulled forward and the first session doesn't jump.
/// - A missed session (the ones Today and the Missed row offer) is still to be done, so it takes its place in program order again. One the
///   lifter has moved on from (the same day trained since) and a skipped one stay where they are.
/// - Each session keeps the pattern's rest before it. A session done early takes no second day; one skipped or missing leaves its day empty.
/// - A session the lifter added isn't part of the pattern and keeps its date. A day that is already taken is stepped over.
///
/// A Flexible block is always laid out whole, every unstarted session whatever its date: moving one session on the calendar lays them all
/// out again through here (`from`, `holding`), and the routes that shift weeks or bring a session back use the same layout (`relaid`), in
/// their preview, so what they show is what they write.
/// What the layout reads of a session, so a preview can lay out ones that are not stored yet.
protocol ProgramEntry: AnyObject {
    var weekIndex: Int { get }
    var date: Date { get }
    var dayLabel: String? { get }
    var skippedAt: Date? { get }
    var hasLoggedSet: Bool { get }
}

extension Session: ProgramEntry {}

extension BlockReschedule {

    static func planRestore(_ meso: MesoBlock, gaps edited: [Int]? = nil, keepsHalvesApart apart: Bool? = nil, style: ScheduleStyle? = nil, from: Date? = nil,
                            holding: [(session: Session, date: Date)] = [], context: ModelContext, now: Date = Date(), calendar: Calendar = .current) -> Plan {
        let newStyle = style.flatMap { $0 == meso.style ? nil : $0 }, target = newStyle ?? meso.style
        func result(_ moves: [Move], _ r: Refusal?) -> Plan {
            var p = plan(.restore(meso, gaps: edited, keepsHalvesApart: apart, style: style), meso, moves, refusal: r, context: context, now: now,
                         calendar: calendar, style: target)
            if r == nil { p.style = newStyle }
            if newStyle == .fixed { p.scheduledStart = ScheduledBlockService.draft(in: context).map { calendar.startOfDay(for: $0.startDate) } }
            if let edited, edited != meso.dayGaps { p.pattern = edited }
            if let apart, apart != meso.keepsHalvesApart { p.keepsHalvesApart = apart }
            return p
        }
        let today = calendar.startOfDay(for: now)
        let program = program(of: meso)
        // Going back to Fixed days moves nothing; an edited pattern or switch is still saved with it.
        if newStyle == .fixed { return result([], nil) }
        // A style can be saved on a block with nothing to lay out.
        func nothing(_ r: Refusal) -> Plan { result([], newStyle == nil ? r : nil) }
        guard let stored = meso.dayGaps, (edited ?? stored).count == stored.count, let slots = slots(of: program, days: stored.count) else { return nothing(.noPattern) }
        let gaps = edited ?? stored
        guard gaps.allSatisfy({ $0 > 0 }) else { return nothing(.noPattern) }

        let missed = Set(SessionItemEditService.overdueSessions(in: meso.sessions, now: now, calendar: calendar).map(\.persistentModelID))
        let remaining = program.indices.filter { i in
            // Flexible, or becoming it: every unstarted one is still ahead, whatever its date.
            isUnstarted(program[i]) && (target == .flexible || calendar.startOfDay(for: program[i].date) >= today || missed.contains(program[i].persistentModelID))
        }
        guard let next = remaining.map({ program[$0].date }).min() else { return nothing(.nothingLeft) }
        // A block waiting to start is no day to step over: reaching it refuses the plan.
        // `holding`: sessions the caller is moving, which hold their new days.
        let taken = Set(standing(besides: remaining.map { program[$0] } + holding.map(\.session), context: context)
            .filter { $0.meso?.status != .draft }.map { calendar.startOfDay(for: $0.date) } + holding.map { calendar.startOfDay(for: $0.date) })

        let start = from ?? max(calendar.startOfDay(for: next), today)
        let day = target == .flexible ? RestPatternSuggestion.days(context: context) : nil
        let dates = layDates(program, remaining, slots: slots, gaps: gaps, day: day.map { read in { read($0) } },
                             halvesApart: apart ?? meso.keepsHalvesApart, from: start, taken: taken, calendar: calendar)
        return result(zip(remaining, dates).map { Move(session: program[$0], oldDate: program[$0].date, newDate: $1) }, nil)
    }

    /// The one layout: the dates for `remaining` (indices into `program`), from `from`, by the pattern, stepping over `taken` days. With
    /// `day` (a Flexible block) conflicting neighbours never fall on two days running. Each date keeps its session's time of day.
    private static func layDates<E: ProgramEntry>(_ program: [E], _ remaining: [Int], slots: [Int], gaps: [Int], day read: ((E) -> RestPatternSuggestion.Day)?,
                                                  halvesApart: Bool, from: Date, taken: Set<Date>, calendar: Calendar) -> [Date] {
        var daysBefore = spacing(program, slots: slots, gaps: gaps), trainedBefore: Int?
        var day = calendar.startOfDay(for: from), previous: Int?
        if let read {
            daysBefore = keepingSimilarDaysApart(daysBefore, program: program, slots: slots, days: gaps.count, halvesApart: halvesApart, day: read)
            // The session trained the day before the layout starts is a neighbour too.
            trainedBefore = program.indices.last { program[$0].hasLoggedSet && calendar.dateComponents([.day], from: calendar.startOfDay(for: program[$0].date), to: day).day == 1 }
        }
        var dates: [Date] = []
        for i in remaining {
            if let previous { day = calendar.date(byAdding: .day, value: daysBefore(i, previous), to: day) ?? day }
            else if let trainedBefore, let read, daysBefore(i, trainedBefore) > 1,
                    read(program[i]).conflicts(with: read(program[trainedBefore]), keepingHalvesApart: halvesApart) {
                day = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            }
            while taken.contains(day) { day = calendar.date(byAdding: .day, value: 1, to: day) ?? day }
            let s = program[i], shift = calendar.dateComponents([.day], from: calendar.startOfDay(for: s.date), to: day).day ?? 0
            dates.append(calendar.date(byAdding: .day, value: shift, to: s.date) ?? day)
            previous = i
        }
        return dates
    }

    /// A session as a preview describes it: where its route puts it before the layout, which may be somewhere it isn't yet.
    final class Slot: ProgramEntry {
        /// nil for one the route is going to make.
        let session: Session?
        var weekIndex: Int, date: Date, dayLabel: String?, skippedAt: Date?, programIndex: Int?
        var hasLoggedSet: Bool, unstarted: Bool
        var lifts: [(exerciseId: String, sets: Int)]

        init(_ s: Session) {
            session = s; weekIndex = s.weekIndex; date = s.date; dayLabel = s.dayLabel; skippedAt = s.skippedAt; programIndex = s.programIndex
            hasLoggedSet = s.hasLoggedSet; unstarted = isUnstarted(s)
            lifts = s.items.map { ($0.exerciseId, $0.targetSets) }
        }

        init(week: Int, date: Date, dayLabel: String?, programIndex: Int?, lifts: [(exerciseId: String, sets: Int)]) {
            session = nil; self.weekIndex = week; self.date = date; self.dayLabel = dayLabel; self.programIndex = programIndex
            hasLoggedSet = false; unstarted = true; self.lifts = lifts
        }
    }

    /// A Flexible block laid out whole as a route would leave it: `entries` are all of `meso`'s sessions after the route, `gone` the ones it
    /// deletes. Returns the date of every unstarted program slot; nil for a Fixed block, or one with no pattern its sessions fit.
    static func relaid(_ entries: [Slot], of meso: MesoBlock, gone: [Session] = [], context: ModelContext, now: Date,
                       calendar: Calendar = .current) -> [ObjectIdentifier: Date]? {
        guard meso.style == .flexible, meso.status == .active, let gaps = meso.dayGaps, gaps.allSatisfy({ $0 > 0 }) else { return nil }
        let program = entries.filter { $0.programIndex != nil }
            .sorted { ($0.weekIndex, $0.programIndex ?? 0, $0.date) < ($1.weekIndex, $1.programIndex ?? 0, $1.date) }
        guard let days = slots(of: program, days: gaps.count) else { return nil }
        let remaining = program.indices.filter { program[$0].unstarted }
        guard let next = remaining.map({ program[$0].date }).min() else { return [:] }
        let laid = Set(remaining.map { ObjectIdentifier(program[$0]) })
        let known = Set((entries.compactMap(\.session) + gone).map(\.persistentModelID))
        let outside = standing(besides: [], context: context).filter { !known.contains($0.persistentModelID) && $0.meso?.status != .draft }.map(\.date)
        let held = entries.filter { !laid.contains(ObjectIdentifier($0)) && $0.skippedAt == nil }.map(\.date)
        let credit = RestPatternSuggestion.liftCredits(context: context)
        let dates = layDates(program, remaining, slots: days, gaps: gaps, day: { entry in
                                 var day = RestPatternSuggestion.Day(name: "")
                                 credit(entry.lifts, &day)
                                 return day
                             },
                             halvesApart: meso.keepsHalvesApart, from: max(calendar.startOfDay(for: next), calendar.startOfDay(for: now)),
                             taken: Set((outside + held).map { calendar.startOfDay(for: $0) }), calendar: calendar)
        return Dictionary(uniqueKeysWithValues: zip(remaining, dates).map { (ObjectIdentifier(program[$0]), $1) })
    }

    /// The days the pattern puts between program session `previous` and the later one `i` (indices into `program`).
    private static func spacing<E: ProgramEntry>(_ program: [E], slots: [Int], gaps: [Int]) -> (_ i: Int, _ previous: Int) -> Int {
        // The slot of the block's nth training day, weeks counted through: two sessions a slot apart are consecutive days of the program.
        let place = program.indices.map { (weeks: program[$0].weekIndex, slot: slots[$0]) }
        let held = Set(program.indices.filter { program[$0].skippedAt == nil }.map { place[$0].weeks * gaps.count + place[$0].slot })
        return { i, previous in
            // Passed over: it comes after a later one, with the rest the pattern puts before its day.
            if i < previous { return gaps[(place[i].slot + gaps.count - 1) % gaps.count] }
            var at = place[i].weeks * gaps.count + place[i].slot - 1
            let stop = place[previous].weeks * gaps.count + place[previous].slot
            var days = gaps[at % gaps.count]
            while at > stop, !held.contains(at) { at -= 1; days += gaps[at % gaps.count] }
            return days
        }
    }

    /// `daysBefore`, with a day between two neighbours that conflict, unless they are neighbours in the pattern: those keep the pattern's
    /// spacing.
    private static func keepingSimilarDaysApart<E: ProgramEntry>(_ daysBefore: @escaping (Int, Int) -> Int, program: [E], slots: [Int], days: Int,
                                           halvesApart: Bool, day: (E) -> RestPatternSuggestion.Day) -> (_ i: Int, _ previous: Int) -> Int {
        // Read once: the closure returned outlives the call.
        let read = program.map(day)
        let place = program.indices.map { program[$0].weekIndex * days + slots[$0] }
        return { i, previous in
            let gap = daysBefore(i, previous)
            guard place[i] != place[previous] + 1, read[i].conflicts(with: read[previous], keepingHalvesApart: halvesApart) else { return gap }
            return max(gap, 2)
        }
    }

    // MARK: Following the lifter (Flexible)

    /// Every other unstarted program session, laid out from `session`'s day with the stored pattern: the ones passed over first (they are
    /// still next in line), then the ones after it, in program order. Neighbours the pattern did not put together, when they conflict
    /// (`Day.conflicts`), never fall on two days running.
    static func planFollow(_ session: Session, context: ModelContext, now: Date = Date(), calendar: Calendar = .current) -> Plan {
        func result(_ moves: [Move], _ r: Refusal?) -> Plan {
            plan(.follow(session), session.meso, moves, refusal: r, context: context, now: now, calendar: calendar)
        }
        guard let meso = session.meso, let (gaps, program, slots) = storedPattern(of: meso),
              let start = program.firstIndex(where: { $0 === session }) else { return result([], .noPattern) }
        let remaining = program.indices.filter { $0 != start && isUnstarted(program[$0]) }
        guard !remaining.isEmpty else { return result([], .nothingLeft) }
        let taken = Set(standing(besides: remaining.map { program[$0] }, context: context).filter { $0.meso?.status != .draft }.map { calendar.startOfDay(for: $0.date) })
        let daysBefore = keepingSimilarDaysApart(spacing(program, slots: slots, gaps: gaps), program: program, slots: slots, days: gaps.count,
                                                 halvesApart: meso.keepsHalvesApart, day: RestPatternSuggestion.days(context: context))

        var day = calendar.startOfDay(for: session.date), previous = start
        var moves: [Move] = []
        for i in remaining {
            day = calendar.date(byAdding: .day, value: daysBefore(i, previous), to: day) ?? day
            while taken.contains(day) { day = calendar.date(byAdding: .day, value: 1, to: day) ?? day }
            let s = program[i], shift = calendar.dateComponents([.day], from: calendar.startOfDay(for: s.date), to: day).day ?? 0
            moves.append(Move(session: s, oldDate: s.date, newDate: calendar.date(byAdding: .day, value: shift, to: s.date) ?? day))
            previous = i
        }
        return result(moves, nil)
    }

    /// Call as a session's first set is logged, before it is stored. In a Flexible block the session's date becomes today and the later
    /// unstarted sessions are laid out from there. Never stops the logging: a layout that fails leaves their dates as they were, and the
    /// next first set lays them out again.
    static func followFirstSet(of session: Session, context: ModelContext, now: Date = Date(), calendar: Calendar = .current,
                               hooks: SessionItemEditService.ApplyHooks = .init()) {
        guard ProgramOrder.applies(to: session), session.meso?.status == .active, session.skippedAt == nil,
              session.status != .completed, !session.hasLoggedSet else { return }
        let today = calendar.startOfDay(for: now)
        if !calendar.isDate(session.date, inSameDayAs: today) {
            session.date = today
            if session.plannedDate != nil { session.plannedDate = today }
        }
        do {
            try apply(planFollow(session, context: context, now: now, calendar: calendar), in: context, calendar: calendar, hooks: hooks)
        } catch RescheduleError.nothingToChange, RescheduleError.refused(.nothingLeft) {
        } catch {
            print("⚠️ Could not lay out the sessions after this one: \(error)")
        }
    }

    /// The sessions of the program itself, in its order; one the lifter added has no place in it.
    static func program(of meso: MesoBlock) -> [Session] { meso.sessions.filter { $0.programIndex != nil }.sorted(by: programOrder) }

    /// The block's stored pattern and which of its days each program session is; nil when there is none, or the sessions don't fit it.
    static func storedPattern(of meso: MesoBlock) -> (gaps: [Int], program: [Session], slots: [Int])? {
        let program = program(of: meso)
        guard let gaps = meso.dayGaps, gaps.allSatisfy({ $0 > 0 }), let slots = slots(of: program, days: gaps.count) else { return nil }
        return (gaps, program, slots)
    }

    /// Week by week: a maintenance block numbers its days again every week.
    static func programOrder(_ a: Session, _ b: Session) -> Bool {
        (a.weekIndex, a.programIndex ?? 0, a.date) < (b.weekIndex, b.programIndex ?? 0, b.date)
    }

    /// Which of the pattern's days each session is. By its day name, from a full week with a name of its own for every day, so a week that lost a session still lines up;
    /// otherwise by its place in a full week. nil when a session fits neither.
    static func slots<E: ProgramEntry>(of program: [E], days: Int) -> [Int]? {
        guard days > 0 else { return nil }
        let weeks = Dictionary(grouping: program, by: \.weekIndex)
        var byName: [String: Int] = [:]
        for w in weeks.keys.sorted() {
            guard let week = weeks[w], week.count == days else { continue }
            let names = week.compactMap(\.dayLabel)
            if Set(names).count == days { for (n, name) in names.enumerated() { byName[name] = n }; break }
        }
        var out: [Int] = []
        for s in program {
            let week = weeks[s.weekIndex] ?? []
            if let n = s.dayLabel.flatMap({ byName[$0] }) { out.append(n) }
            else if week.count == days, let n = week.firstIndex(where: { $0 === s }) { out.append(n) }
            else { return nil }
        }
        return out
    }

    // MARK: The pattern in words

    /// "Lower A, 2 rest days, then four days in a row". nil without a stored pattern, or when the sessions don't fit it.
    static func patternText(_ meso: MesoBlock) -> String? {
        guard let gaps = meso.dayGaps, let names = dayNames(meso) else { return nil }
        return patternText(gaps: gaps, names: names)
    }

    /// The name of each of the pattern's training days, in order.
    static func dayNames(_ meso: MesoBlock) -> [String]? {
        let program = program(of: meso)
        guard let days = meso.dayGaps?.count, let slots = slots(of: program, days: days) else { return nil }
        return (0..<days).map { n in program.indices.first { slots[$0] == n && program[$0].dayLabel != nil }.flatMap { program[$0].dayLabel } ?? "Day \(n + 1)" }
    }

    static func patternText(gaps: [Int], names: [String]) -> String {
        let words = ["zero", "one", "two", "three", "four", "five", "six", "seven"]
        var parts: [String] = [], first = 0
        for i in gaps.indices where gaps[i] > 1 || i == gaps.count - 1 {
            let run = i - first + 1
            parts.append(run == 1 ? names.indices.contains(first) ? names[first] : "one day" : "\(words.indices.contains(run) ? words[run] : "\(run)") days in a row")
            if gaps[i] > 1 { parts.append("\(gaps[i] - 1) rest day\(gaps[i] == 2 ? "" : "s")") }
            first = i + 1
        }
        if !gaps.contains(where: { $0 > 1 }) { parts.append("no rest days") }
        else if parts.count > 1 { parts[parts.count - 1] = "then " + parts[parts.count - 1] }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

// MARK: - Flexible: ask before the first set

extension BlockReschedule {

    /// What to ask before the first set of `session` is logged in a Flexible block, or nil to log it. It asks when the pattern's rest after
    /// the last session trained is not over yet (a second session the same day included), or when a session that conflicts with it
    /// (`Day.conflicts`) was trained the day before. Sessions the lifter added are neutral: never asked about, and not counted as trained.
    static func startQuestion(for session: Session, context: ModelContext, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard ProgramOrder.applies(to: session), let meso = session.meso, meso.status == .active, session.skippedAt == nil,
              session.status != .completed, !session.hasLoggedSet else { return nil }
        let today = calendar.startOfDay(for: now)
        func daysAgo(_ s: Session) -> Int { calendar.dateComponents([.day], from: calendar.startOfDay(for: s.date), to: today).day ?? 0 }
        let trained = ((try? context.fetch(FetchDescriptor<Session>())) ?? [])
            .filter { $0 !== session && $0.hasLoggedSet && !$0.isAddedByLifter && daysAgo($0) >= 0 }
            .sorted { ($1.date, $1.programIndex ?? 0) < ($0.date, $0.programIndex ?? 0) }        // the latest first

        var before: Session?
        if let (gaps, program, slots) = storedPattern(of: meso), let last = trained.first(where: { $0.meso === meso }),
           let at = program.firstIndex(where: { $0 === last }), daysAgo(last) < gaps[slots[at]] {
            before = last
        }
        if before == nil {
            let day = RestPatternSuggestion.days(context: context), starting = day(session)
            before = trained.first { daysAgo($0) == 1 && starting.conflicts(with: day($0), keepingHalvesApart: meso.keepsHalvesApart) }
        }
        guard let before else { return nil }
        let days = daysAgo(before)
        let when = days == 0 ? "today" : days == 1 ? "yesterday" : "\(days) days ago"
        return "\(before.dayLabel ?? "A session") was \(when). Start anyway?"
    }
}
