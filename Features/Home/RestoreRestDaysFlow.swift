import SwiftUI
import SwiftData

/// Text for the "Schedule and rest days" screen. Pure, so the tests read the same strings the screen shows.
enum RestoreRestDaysText {
    static let title = "Schedule and rest days"
    static let styleHeader = "Schedule"
    static func styleName(_ s: ScheduleStyle) -> String { s == .flexible ? "Flexible" : "Fixed days" }
    static let styleNotes = "Fixed days: each session has its own date, and one that passes is shown as missed.\nFlexible: sessions are done in program order whenever you train; a date is only the earliest it is expected."
    static let footer = "Only dates, the schedule style, this rest pattern and the switch change: loads, weeks, exercises and logged work stay as they are. A backup is made first."
    static let switchTitle = "No same body half on back-to-back days"
    static let switchNote = "Counts two upper days, or two lower days, as too alike to train back to back. Your rest pattern changes only if you change it."
    static let nothingToChange = "Your sessions already have their rest days, so there's nothing to move."

    /// The menu item is there for any block; the rest pattern's controls only for one that knows its pattern.
    static let suggestTitle = "Suggest"
    static func editorFooter(keepingHalvesApart: Bool) -> String {
        "Suggest fills in a rest day only where two neighbouring days train \(keepingHalvesApart ? "the same half of the body" : "mostly the same muscles"). Add more if you want them. Nothing changes until you confirm."
    }
    static func rest(_ days: Int) -> String { days == 0 ? "No rest day after" : "\(days) rest day\(days == 1 ? "" : "s") after" }

    /// A pattern that isn't whole weeks long moves on through the week; nil for one that stays put.
    static func weekdayNote(_ gaps: [Int]) -> String? {
        let days = gaps.reduce(0, +)
        return days % 7 == 0 ? nil : "This pattern repeats every \(days) days, not 7, so your training days will stop falling on the same weekdays."
    }

    static func isOffered(for block: MesoBlock?) -> Bool { block != nil }

    static func day(_ d: Date) -> String { d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
    static func sessions(_ n: Int) -> String { "\(n) session\(n == 1 ? "" : "s")" }

    static func missed(_ plan: BlockReschedule.Plan, calendar: Calendar = .current) -> [BlockReschedule.Move] {
        plan.moves.filter { calendar.startOfDay(for: $0.oldDate) < calendar.startOfDay(for: plan.now) }
    }

    /// Where the layout starts, and what happens to missed sessions.
    static func startLine(_ plan: BlockReschedule.Plan, calendar: Calendar = .current) -> String {
        guard let first = plan.moves.first else { return "" }
        let missed = missed(plan, calendar: calendar).count
        guard missed > 0 else { return "Starts from your next session, \(first.session.dayLabel ?? "Session") on \(day(first.newDate))." }
        return "Starts \(calendar.isDate(first.newDate, inSameDayAs: plan.now) ? "today" : "on \(day(first.newDate))") with the \(sessions(missed)) you missed, in program order. Skip a missed session first if you don't want to do it."
    }

    static func summary(_ plan: BlockReschedule.Plan) -> [String] {
        var lines = plan.changes.isEmpty ? ["No session moves"] : ["\(plan.changes.count) of \(sessions(plan.moves.count)) move\(plan.changes.count == 1 ? "s" : "")"]
        if let before = plan.endBefore, let after = plan.endAfter {
            lines.append(before == after ? "The block still ends \(day(after))" : "The block ends \(day(after)) (now \(day(before)))")
        }
        if let run = plan.longestRunAfter {
            let now = plan.longestRunBefore.map { $0.days == run.days ? "" : " (now \($0.days))" } ?? ""
            lines.append("Longest run of training days: \(run.days)\(now), \(day(run.first)) to \(day(run.last))")
        }
        if plan.pattern != nil { lines.append("The new rest pattern is saved to this block") }
        if let apart = plan.keepsHalvesApart { lines.append("The switch is saved to this block as \(apart ? "on" : "off")") }
        if plan.style == .flexible { lines.append("This block becomes Flexible") }
        if plan.style == .fixed {
            lines.append("This block goes back to Fixed days. Nothing moves; a session dated in the past shows as missed")
            if let start = plan.scheduledStart {
                lines.append("Your next block starts \(day(start)): from that day, sessions of this block not done are skipped and later ones removed")
            }
        }
        return lines
    }

    /// "Upper A  Mon, Dec 28 → Wed, Dec 30", or "Lower C  Sat, Dec 26 (stays)".
    static func line(_ m: BlockReschedule.Move) -> String {
        let name = m.session.dayLabel ?? "Session"
        return m.changes ? "\(name)  \(day(m.oldDate)) → \(day(m.newDate))" : "\(name)  \(day(m.oldDate)) (stays)"
    }

    static func confirmTitle(_ plan: BlockReschedule.Plan) -> String {
        if let style = plan.style {
            return plan.changes.isEmpty ? "Back up and switch to \(styleName(style))"
                : "Back up, switch to \(styleName(style)) and move \(sessions(plan.changes.count))"
        }
        if !plan.changes.isEmpty { return "Back up and move \(sessions(plan.changes.count))" }
        return plan.pattern == nil && plan.keepsHalvesApart != nil ? "Back up and save the switch" : "Back up and save the pattern"
    }

    static func refusalText(_ r: BlockReschedule.Refusal) -> String {
        switch r {
        case .notMovable: return "This session is done, started or skipped, so it can't move."
        case .notLater, .targetInPast: return "Sessions can only move to today or later."
        case .nextBlockStarts(let d, let start):
            return "A session would land on \(day(d)), and your next block starts \(day(start)). Move that start later, or let this block end there."
        case .dayTaken(let d, let occupant): return "\(day(d)) already has \(occupant), which can't move."
        case .noPattern: return "This block's rest days aren't known, so they can't be put back."
        case .nothingLeft: return "This block has no sessions left to lay out."
        }
    }

    static func errorText(_ e: BlockReschedule.RescheduleError) -> String {
        switch e {
        case .refused(let r): return refusalText(r) + " Nothing was changed."
        case .nothingToChange: return nothingToChange
        case .planStale: return "The schedule changed since the preview. Nothing was changed: review the updated preview."
        case .verificationFailed: return "The change couldn't be verified, so nothing was written."
        case .saveFailed: return "The change couldn't be saved, so nothing was written."
        }
    }
}

struct RestoreRestDaysFlow: View {
    @Environment(\.modelContext) private var modelContext
    let meso: MesoBlock
    let onFinish: () -> Void

    @State private var plan: BlockReschedule.Plan?
    /// The pattern as edited here; the block keeps its own until the lifter confirms.
    @State private var gaps: [Int] = []
    /// The switch as edited here, stored with the pattern on confirm.
    @State private var keepsHalvesApart = false
    /// The schedule style as chosen here, stored on confirm.
    @State private var style = ScheduleStyle.fixed
    @State private var suggestion: RestPatternSuggestion.Suggestion?
    @State private var errorMessage: String?
    @StateObject private var seedGuard = SeedBackupGuard()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(RestoreRestDaysText.styleHeader, selection: $style) {
                        ForEach(ScheduleStyle.allCases, id: \.self) { Text(RestoreRestDaysText.styleName($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(RestoreRestDaysText.styleHeader)
                } footer: {
                    Text(RestoreRestDaysText.styleNotes)
                }
                if let names = BlockReschedule.dayNames(meso), names.count == gaps.count { editor(names) }
                if let plan { preview(plan) }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red).font(.callout) } }
            }
            .onAppear { if plan == nil { gaps = meso.dayGaps ?? []; keepsHalvesApart = meso.keepsHalvesApart; style = meso.style; refresh() } }
            .onChange(of: style) { refresh() }
            .onChange(of: gaps) { refresh() }
            .onChange(of: keepsHalvesApart) { suggestion = nil; refresh() }
            .seedBackupGuard(seedGuard)
            .navigationTitle(RestoreRestDaysText.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onFinish).disabled(seedGuard.isBackingUp) } }
            .safeAreaInset(edge: .bottom) {
                if let plan, plan.isApplicable {
                    Button { confirm(plan) } label: {
                        Text(seedGuard.isBackingUp ? "Backing up…" : RestoreRestDaysText.confirmTitle(plan)).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(seedGuard.isBackingUp)
                    .padding()
                    .background(.bar)
                }
            }
        }
    }

    /// "Rest days after" each training day, and why the suggestion is what it is while it is the one shown.
    @ViewBuilder
    private func editor(_ names: [String]) -> some View {
        Section {
            ForEach(names.indices, id: \.self) { n in
                // 0 to 3; a block that already rests longer after a day keeps that within reach.
                Stepper(value: Binding(get: { gaps[n] - 1 }, set: { gaps[n] = $0 + 1 }), in: 0...max(3, (meso.dayGaps?[n] ?? 1) - 1)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(names[n])
                        Text(RestoreRestDaysText.rest(gaps[n] - 1)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button(RestoreRestDaysText.suggestTitle) {
                suggestion = RestPatternSuggestion.suggest(for: meso, keepingHalvesApart: keepsHalvesApart, context: modelContext)
                if let suggestion { gaps = suggestion.gaps }
            }
        } header: {
            Text("Rest days after each day")
        } footer: {
            Text(RestoreRestDaysText.editorFooter(keepingHalvesApart: keepsHalvesApart))
        }
        Section {
            Toggle(RestoreRestDaysText.switchTitle, isOn: $keepsHalvesApart)
            // Beside the switch it is about. It goes once the switch is touched; only the lifter turns it on.
            if let advice = suggestion?.switchAdvice { Text(advice).font(.callout) }
        } footer: {
            Text(RestoreRestDaysText.switchNote)
        }
        Section("The pattern") {
            Text(BlockReschedule.patternText(gaps: gaps, names: names))
            if let note = RestoreRestDaysText.weekdayNote(gaps) { Text(note).font(.callout).foregroundStyle(.orange) }
        }
        if let suggestion, suggestion.gaps == gaps {
            Section("Why this suggestion") { ForEach(suggestion.reasons, id: \.self) { Text($0).font(.callout) } }
        }
    }

    @ViewBuilder
    private func preview(_ plan: BlockReschedule.Plan) -> some View {
        if let refusal = plan.refusal {
            Section { Text(RestoreRestDaysText.refusalText(refusal)).foregroundStyle(.secondary) }
        } else if !plan.isApplicable {
            Section { Text(RestoreRestDaysText.nothingToChange).foregroundStyle(.secondary) }
        } else {
            Section {
                ForEach(RestoreRestDaysText.summary(plan), id: \.self) { Text($0) }
                Text(RestoreRestDaysText.startLine(plan)).font(.callout).foregroundStyle(.secondary)
            } footer: {
                Text(RestoreRestDaysText.footer)
            }
            let weeks = Dictionary(grouping: plan.moves, by: { $0.session.weekIndex })
            ForEach(weeks.keys.sorted(), id: \.self) { week in
                Section("Week \(week)") {
                    ForEach(weeks[week] ?? [], id: \.session.persistentModelID) { m in
                        Text(RestoreRestDaysText.line(m)).foregroundStyle(m.changes ? .primary : .secondary)
                    }
                }
            }
        }
    }

    private func refresh() {
        plan = BlockReschedule.planRestore(meso, gaps: gaps.isEmpty ? nil : gaps, keepsHalvesApart: keepsHalvesApart, style: style, context: modelContext)
    }

    /// A verified backup first; if it fails nothing is changed (see SeedBackupGuard).
    private func confirm(_ plan: BlockReschedule.Plan) {
        errorMessage = nil
        seedGuard.run(container: modelContext.container) {
            do {
                try BlockReschedule.apply(plan, in: modelContext)
                Haptics.success()
                onFinish()
            } catch let e as BlockReschedule.RescheduleError {
                errorMessage = RestoreRestDaysText.errorText(e)
                if e == .planStale { refresh() }
            } catch {
                errorMessage = "The change couldn't be saved, so nothing was written."
            }
        }
    }
}
