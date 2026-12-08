// Features/Settings/PreparedProgramSheet.swift
import SwiftUI
import SwiftData

/// The hidden entry to `PreparedWaveProgram` (Settings > About: press and hold the build line for two seconds). Shows the start
/// date, what will be replaced and which lifts already exist, then loads the block behind a confirmation and a verified backup.
struct PreparedProgramSheet: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @StateObject private var seedGuard = SeedBackupGuard()

    @State private var startDate: Date = PreparedProgramSheet.defaultStart()
    @State private var deloadFirst = false
    @State private var confirming = false
    /// The sessions the lifter confirmed to skip (nil: a plain load). Set when the button is tapped, checked again by the seeder.
    @State private var skipIDs: Set<UUID>?
    @State private var failure: String?
    @State private var loaded: PreparedProgramSeeder.LoadSummary?
    @State private var loadedScheduled = false
    @State private var scheduleConfirm = false

    /// A start after today seeds a block that waits for its day; a start today loads it now.
    private var scheduling: Bool { Calendar.current.startOfDay(for: startDate) > Calendar.current.startOfDay(for: Date()) }

    /// The next Friday on or after today.
    static func defaultStart(now: Date = Date(), calendar: Calendar = .current) -> Date {
        var d = calendar.startOfDay(for: now)
        for _ in 0..<7 where calendar.component(.weekday, from: d) != PreparedWaveProgram.trainingWeekdays[0] {
            d = calendar.date(byAdding: .day, value: 1, to: d) ?? d
        }
        return d
    }

    private var plan: PreparedProgramSeeder.Plan {
        PreparedProgramSeeder.plan(startDate: startDate, deloadFirst: deloadFirst, context: context)
    }

    var body: some View {
        let plan = plan
        let issues = scheduling ? PreparedProgramSeeder.scheduleIssues(startDate: startDate) : plan.hardIssues
        NavigationStack {
            Form {
                if let loaded {
                    Section("Loaded") {
                        Text("\(loadedScheduled ? "The program is scheduled as your next block (Program tab). Your current block keeps running; the opening loads are recalculated on the start day. Preview: " : "The program is now your active block. Opening loads: ")\(loaded.sized) set from your history, \(loaded.anchored) kept from the history anchor, \(loaded.empty) left empty (enter on the day).")
                            .accessibilityIdentifier("preparedProgramLoaded")
                    }
                } else {
                    Section {
                        Text("Heavy / moderate wave: week A heavy, week B moderate, six times (12 weeks). Six days, Friday to Wednesday, Thursday off. RIR 2 in weeks 1 to 4, then 1.")
                        Toggle("Start with a deload week", isOn: $deloadFirst)
                        DatePicker("Start (a Friday)", selection: $startDate, displayedComponents: .date)
                        Text("\(plan.totalWeeks) weeks from \(plan.startDay.formatted(date: .abbreviated, time: .omitted)).")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if !issues.isEmpty {
                        Section(scheduling ? "Can't schedule yet" : "Can't load yet") {
                            ForEach(issues, id: \.self) { Text($0).foregroundStyle(.red) }
                        }
                    } else if !scheduling && !plan.toSkip.isEmpty {
                        // Planned sessions of the current block between today and the start: they can be skipped to load now.
                        Section("\(plan.toSkip.count) unfinished session\(plan.toSkip.count == 1 ? "" : "s") before the start") {
                            ForEach(plan.toSkip, id: \.persistentModelID) { s in
                                Text("\(s.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())) · \(s.dayLabel ?? "Session")")
                            }
                            Text("Skipping marks them skipped and leaves them in your archived block as they are. Nothing already done or started is touched.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section("What happens") {
                        if scheduling {
                            Text("The program is seeded now as your next block and starts \(plan.startDay.formatted(date: .abbreviated, time: .omitted)). Your current block and its sessions are not touched until then; you can view and edit the new block in the Program tab. On the start day the opening loads are recalculated from your latest data (what you edit stays), sessions of the old block still unfinished are skipped, and its planned sessions from the start day on are removed.")
                            if let waiting = ScheduledBlockService.draft(in: context) {
                                Text("This replaces the block already scheduled: \(ScheduledBlockService.description(of: waiting)).").font(.footnote).foregroundStyle(.orange)
                            }
                        } else {
                            Text(plan.replace.message)
                            Text("Your current block is archived. Your profile is not changed.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section(plan.missing.isEmpty ? "Exercises (all found)" : "Exercises (\(plan.missing.count) will be added)") {
                        ForEach(plan.rows) { row in
                            HStack {
                                Text("\(row.day) \(row.slot): \(row.resolution.name)")
                                Spacer()
                                if row.resolution.isMissing { Text("new").font(.footnote).foregroundStyle(.orange) }
                            }
                        }
                    }
                    Section {
                        if scheduling {
                            Button("Schedule for \(plan.startDay.formatted(date: .abbreviated, time: .omitted))") { scheduleConfirm = true }
                                .disabled(!issues.isEmpty)
                                .accessibilityIdentifier("preparedProgramSchedule")
                        } else {
                        Button(plan.canSkipAndLoad ? "Skip these \(plan.toSkip.count) session\(plan.toSkip.count == 1 ? "" : "s") and load" : "Load program") {
                            skipIDs = plan.canSkipAndLoad ? Set(plan.toSkip.compactMap(\.id)) : nil
                            confirming = true
                        }
                        .disabled(!(plan.isAllowed || plan.canSkipAndLoad))
                        .accessibilityIdentifier("preparedProgramLoad")
                        }
                    }
                }
            }
            .navigationTitle("Prepared program")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(loaded == nil ? "Cancel" : "Done") { dismiss() } } }
            .alert(skipIDs == nil ? "Load this program?" : "Skip \(skipIDs?.count ?? 0) sessions and load?", isPresented: $confirming) {
                Button(skipIDs == nil ? "Load" : "Skip and load", role: .destructive) { load() }
                Button("Cancel", role: .cancel) { skipIDs = nil }
            } message: {
                Text(skipIDs == nil ? "\(plan.replace.message) A backup is taken first."
                     : "The \(skipIDs?.count ?? 0) unfinished sessions before the start are marked skipped. \(plan.replace.message) A backup is taken first.")
            }
            .alert("Schedule this program?", isPresented: $scheduleConfirm) {
                Button("Schedule") { scheduleBlock() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It becomes your active block on \(startDate.formatted(date: .abbreviated, time: .omitted)). Your current block keeps running until then. A backup is taken first.") }
            .alert("Couldn't load the program", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
            .seedBackupGuard(seedGuard)
        }
    }

    private func scheduleBlock() {
        let start = startDate, deload = deloadFirst
        DispatchQueue.main.async {
            seedGuard.run(container: context.container) {
                do { loaded = try PreparedProgramSeeder.schedule(startDate: start, deloadFirst: deload, context: context); loadedScheduled = true }
                catch { failure = error.localizedDescription }
            }
        }
    }

    private func load() {
        let start = startDate, deload = deloadFirst, skipping = skipIDs
        DispatchQueue.main.async {
            // A verified backup first; if it fails the program is not loaded (see SeedBackupGuard).
            seedGuard.run(container: context.container) {
                do { loaded = try PreparedProgramSeeder.apply(startDate: start, deloadFirst: deload, skipping: skipping, context: context) }
                catch { failure = error.localizedDescription }
            }
        }
    }
}
