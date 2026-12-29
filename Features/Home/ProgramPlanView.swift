import SwiftUI
import SwiftData

/// Shows the active future block when available, otherwise falls back to legacy future sessions.
/// Change-program actions are owned by `HomeView`.
struct ProgramPlanView: View {
    @Environment(\.modelContext) private var modelContext
    /// Read and derived when this list shows and the data has changed (see `TabData`), never in the body.
    @StateObject private var data = TabData<ProgramData>()
    
    var onViewMesoSummary: (() -> Void)? = nil
    /// Opens the Change Program wizard (owned by `HomeView`).
    var onChangeProgram: (() -> Void)? = nil
    

    // Sessions missed more than two days ago (the Missed row): Do today / Move / Skip.
    @State private var placingMissed: OverdueRequest?
    @State private var skippingMissed: Session?
    @State private var unskipping: SessionItemEditService.UndoSkipPlan?
    @State private var showSkipped = false

    // Swipe delete (surgical)
    @State private var sessionPendingDelete: Session?
    @State private var showDeleteConfirm = false

    // Insert deload week
    @State private var showInsertDeload = false
    @State private var showRemoveDeload = false
    @State private var showStartNextMeso = false
    @State private var showSameEveryWeek = false
    @State private var showUndoSameWeek = false
    @State private var showRestoreRestDays = false
    @State private var removeDeloadWeek: Int?

    // Add session (date-targeted)
    @State private var showAddSessionSheet = false
    @State private var newSessionDate = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var newSessionDayLabel: String = ""
    @State private var addSessionErrorMessage: String?
    @State private var showAddSessionError = false


    // MARK: - Body

    private struct ProgramData {
        let sessions: [Session]
        let visible: [Session]
        let meso: MesoBlock?
        let replacedCount: Int
        let scheduledStart: Date?
        let countText: String
        let olderMissed: [Session]
        let skipped: [Session]
        let weeks: [WeekGroup]
        let dayNumbers: [PersistentIdentifier: Int]
        let sameWeekOffered: Bool
        let sameWeekUndoOffered: Bool
    }

    private func read() -> ProgramData {
        RecomputeCounter.count("program", modelContext)
        let sessions = (try? modelContext.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))) ?? []
        let meso = sessions.first(where: { $0.meso?.status == .active })?.meso
        var visible = ProgramListSessions.activeBlockFuture(sessions)
        if visible.isEmpty {
            let today0 = Calendar.current.startOfDay(for: Date())
            visible = sessions.filter { $0.status != .completed && $0.skippedAt == nil && $0.date >= today0 }
        }
        let grouped = Dictionary(grouping: visible) { $0.weekIndex }
        let weeks = grouped.keys.sorted().map { week in
            let rows = ProgramWeekOrder.rows(grouped[week] ?? [])
            return WeekGroup(weekIndex: week, sessions: rows, title: weekTitle(week: week, sessions: rows, activeMeso: meso))
        }
        RecomputeCounter.count("olderMissed", modelContext)
        return ProgramData(
            sessions: sessions, visible: visible, meso: meso,
            replacedCount: ProgramListSessions.replacedCount(sessions),
            scheduledStart: ScheduledBlockService.scheduledStart(in: sessions),
            countText: ProgramListSessions.countText(meso, upcoming: visible.count),
            olderMissed: SessionItemEditService.olderMissed(in: sessions),
            skipped: ProgramListSessions.skipped(sessions),
            weeks: weeks,
            dayNumbers: Dictionary(visible.map { ($0.persistentModelID, $0.dayNumberInWeek) }, uniquingKeysWith: { first, _ in first }),
            sameWeekOffered: meso.map { SessionItemEditService.sameWeekTypes(in: $0).contains { $0.remaining > 0 } } ?? false,
            sameWeekUndoOffered: meso.map { SessionItemEditService.sameWeekUndoRecord(for: $0) != nil } ?? false
        )
    }

    // A session deleted since the last read is left out, never touched.
    private var sessions: [Session] { data.value?.sessions.filter(\.isLive) ?? [] }
    private var visibleSessions: [Session] { data.value?.visible.filter(\.isLive) ?? [] }
    private var activeMesoBlock: MesoBlock? { data.value?.meso.flatMap { $0.isDeleted || $0.modelContext == nil ? nil : $0 } }
    private var replacedCount: Int { data.value?.replacedCount ?? 0 }
    private var olderMissed: [Session] { data.value?.olderMissed.filter(\.isLive) ?? [] }
    private var skippedSessions: [Session] { data.value?.skipped.filter(\.isLive) ?? [] }

    private var activeBlockName: String? {
        activeMesoBlock?.name
    }

    private var activeBlockStartDate: Date? {
        activeMesoBlock?.startDate
    }

    var body: some View {
        content
    }

    private var activeBlockHeaderSection: some View {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(activeBlockName ?? "Program")
                            .font(.headline)
                        Spacer()
                        // The block-changing actions live behind one menu; each is previewed and confirmed on its own screen.
                        Menu {
                            // The header row below is the one entry for rebuilding the program; no second entry here.
                            if activeMesoBlock != nil {
                                Button { showStartNextMeso = true } label: { Label("Start next meso from this one", systemImage: "arrow.triangle.branch") }
                                Button { showInsertDeload = true } label: { Label("Insert deload week", systemImage: "arrow.down.to.line") }
                                if RestoreRestDaysText.isOffered(for: activeMesoBlock) {
                                    Button { showRestoreRestDays = true } label: { Label(RestoreRestDaysText.title, systemImage: "calendar.badge.clock") }
                                }
                                if data.value?.sameWeekOffered == true {
                                    Button { showSameEveryWeek = true } label: { Label(SameWeekText.menuTitle, systemImage: "equal.circle") }
                                }
                                if data.value?.sameWeekUndoOffered == true {
                                    Button { showUndoSameWeek = true } label: { Label(SameWeekText.undoTitle, systemImage: "arrow.uturn.backward") }
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.title3)
                        }
                        .accessibilityLabel("Block actions")
                    }

                    if let startDate = activeBlockStartDate {
                        Text("Active since \(startDate.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(data.value?.countText ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if replacedCount > 0, let start = data.value?.scheduledStart {
                        Text("\(replacedCount) more from \(start.formatted(.dateTime.month(.abbreviated).day())) on are replaced by the scheduled block.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // Not only in the menu: it is how goal, equipment, schedule, session length and joints are changed.
                    if let onChangeProgram {
                        ChangeProgramRow(action: onChangeProgram)
                            .padding(.top, 6)
                    }

                    if onViewMesoSummary != nil {
                        Button {
                            onViewMesoSummary?()
                        } label: {
                            Label("View Meso Summary", systemImage: "chart.bar.xaxis")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .padding(.top, 2)
                    }
                }
                .padding(.vertical, 4)

                // Its own row: a link inside the card above took its tap on Change program.
                if let block = activeMesoBlock {
                    NavigationLink { SetsPerMuscleView(block: block) } label: {
                        Label("Sets per muscle", systemImage: "chart.bar.doc.horizontal").font(.caption)
                    }
                }
            }
        }
    
    /// One row at the top, closed until tapped.
    private var skippedSection: some View {
        Section {
            DisclosureGroup(ProgramListSessions.skippedTitle(skippedSessions.count), isExpanded: $showSkipped) {
                ForEach(skippedSessions) { session in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.dayLabel ?? "Session").font(.subheadline)
                            Text("Week \(session.weekIndex) · \(session.date.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Undo skip") { unskipping = SessionItemEditService.planUndoSkip(session, context: modelContext) }
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var content: some View {
        List {
            if !skippedSessions.isEmpty {
                skippedSection
            }

            ScheduledBlockSection()

            if activeBlockName != nil {
                activeBlockHeaderSection
            }

            if !olderMissed.isEmpty {
                Section {
                    MissedSessionsRow(sessions: olderMissed, onPlace: { placingMissed = $0 }, onSkip: { skippingMissed = $0 })
                }
            }

            if data.value != nil && visibleSessions.isEmpty {
                emptyStateSection
            } else {
                ForEach(data.value?.weeks ?? []) { weekGroup in
                    Section(
                        header: VStack(alignment: .leading, spacing: 2) {
                            Text(weekGroup.title)
                                .font(.headline)

                            InsertedDeloadHeader(
                                isInserted: weekGroup.sessions.contains(where: { $0.isLive && $0.insertedDeload == true }),
                                onRemove: {
                                    removeDeloadWeek = weekGroup.weekIndex
                                    showRemoveDeload = true
                                }
                            )


                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    ) {
                        ForEach(Array(weekGroup.sessions.filter(\.isLive).enumerated()), id: \.element.id) { index, session in
                            NavigationLink {
                                ProgramDayDetailView(session: session)
                            } label: {
                                programRow(
                                                                    for: session,
                                                                    computedWeek: weekGroup.weekIndex,
                                                                    computedDay: data.value?.dayNumbers[session.persistentModelID] ?? 1
                                )
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if session.status == .planned && session.items.isEmpty {
                                    Button(role: .destructive) {
                                        sessionPendingDelete = session
                                        showDeleteConfirm = true
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }

        }
        .computes(data) { read() }
        .alert(unskipping.map(UndoSkipText.title) ?? "", isPresented: Binding(get: { unskipping != nil }, set: { if !$0 { unskipping = nil } }),
               presenting: unskipping) { plan in
            if plan.blockedByNextStart == nil {
                Button("Undo skip") { _ = try? SessionItemEditService.undoSkip(plan.session, context: modelContext) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { plan in
            Text(UndoSkipText.message(plan))
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    newSessionDate = Date()
                    newSessionDayLabel = ""
                    showAddSessionSheet = true
                } label: {
                    Label("Add Session", systemImage: "plus")
                }
            }
        }
        .sheet(item: $placingMissed) { request in
            OverdueMoveFlow(request: request, onFinish: { placingMissed = nil })
        }
        .alert("Skip this session?", isPresented: Binding(get: { skippingMissed != nil }, set: { if !$0 { skippingMissed = nil } })) {
            Button("Skip", role: .destructive) {
                if let s = skippingMissed { try? SessionItemEditService.skip(s, in: modelContext) }
                skippingMissed = nil
            }
            Button("Cancel", role: .cancel) { skippingMissed = nil }
        } message: {
            Text(NothingLoggedText.message)
        }
        .sheet(isPresented: $showSameEveryWeek) {
            if let block = activeMesoBlock { SameEveryWeekFlow(meso: block, onFinish: { showSameEveryWeek = false }) }
        }
        .alert(SameWeekText.undoTitle, isPresented: $showUndoSameWeek) {
            Button("Undo", role: .destructive) { if let block = activeMesoBlock { _ = try? SessionItemEditService.undoSameEveryWeek(meso: block, in: modelContext) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(activeMesoBlock.flatMap { SessionItemEditService.sameWeekUndoRecord(for: $0) }.map { SameWeekText.undoMessage($0) } ?? "")
        }
        .sheet(isPresented: $showRemoveDeload) {
            if let block = activeMesoBlock {
                RemoveDeloadFlow(meso: block, week: removeDeloadWeek, onFinish: { showRemoveDeload = false })
            }
        }
        .sheet(isPresented: $showRestoreRestDays) {
            if let block = activeMesoBlock { RestoreRestDaysFlow(meso: block, onFinish: { showRestoreRestDays = false }) }
        }
        .sheet(isPresented: $showInsertDeload) {
            if let block = activeMesoBlock {
                InsertDeloadFlow(meso: block, onFinish: { showInsertDeload = false })
            }
        }
        .sheet(isPresented: $showStartNextMeso) {
            if let block = activeMesoBlock {
                StartNextMesoFlow(meso: block, onFinish: { showStartNextMeso = false })
            }
        }
        .sheet(isPresented: $showAddSessionSheet) {
            // keep your existing sheet content
            addSessionSheet
        }
        .alert("Couldn’t add session", isPresented: $showAddSessionError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(addSessionErrorMessage ?? "Unknown error")
        }
        .confirmationDialog(
            "Delete this planned session?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                deletePendingSession()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Group {
                if let s = sessionPendingDelete {
                    Text("\(s.date.formatted(date: .abbreviated, time: .omitted)) • \(s.items.count) exercise\(s.items.count == 1 ? "" : "s")")
                } else {
                    Text("")
                }
            }
        }
    }

    
    private var addSessionSheet: some View {
        NavigationStack {
            Form {
                Section("Create session for date") {
                    DatePicker(
                        "Date",
                        selection: $newSessionDate,
                        displayedComponents: [.date]
                    )

                    TextField("Day label (optional)", text: $newSessionDayLabel)
                        .textInputAutocapitalization(.words)
                }

                let repeats = AddedSessionRepeat.options(in: sessions)
                if !repeats.isEmpty {
                    Section {
                        ForEach(repeats) { option in
                            Button { repeatSession(option, on: newSessionDate) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.name)
                                    Text("Last done \(option.date.formatted(date: .abbreviated, time: .omitted)) · \(option.exerciseCount) exercise\(option.exerciseCount == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text("Repeat")
                    } footer: {
                        Text("One tap adds it on the date above, with its exercises, sets and reps, and the last load you used for each.")
                    }
                }

                Section("Quick pick") {
                    Button("Tomorrow") {
                        newSessionDate = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
                    }
                }

                Section {
                    Button("Create") {
                        addSession(for: newSessionDate, dayLabel: newSessionDayLabel)
                    }
                }

                Section("Advanced") {
                    Button("Append extra session to end of meso") {
                        addExtraSession()
                        showAddSessionSheet = false
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Add Session")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showAddSessionSheet = false }
                }
            }
        }
    }

    // MARK: - Week math

    // MARK: - Week math

    private func weekIndex(for date: Date) -> Int {
        if let exact = visibleSessions.first(where: { Calendar.current.isDate($0.date, inSameDayAs: date) }) {
            return exact.weekIndex
        }
        return 1
    }

    /// 1-based training day within a training week (the week's non-completed sessions in date order)
    private func dayIndexInWeek(for date: Date) -> Int {
        let day = Calendar.current.startOfDay(for: date)

        let sameWeekSessions = visibleSessions
            .filter {
                $0.weekIndex == weekIndex(for: day) &&
                $0.status != .completed
            }
            .sorted { $0.date < $1.date }

        if let idx = sameWeekSessions.firstIndex(where: {
            Calendar.current.isDate($0.date, inSameDayAs: day)
        }) {
            return idx + 1
        }

        return 1
    }

    // MARK: - Optional: realign stored weekIndex so other screens match

    

    // MARK: - Add Session (date-targeted)

    private func addSession(for date: Date, dayLabel: String?) {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: date)

        // Block duplicates with an explicit alert (no silent failure).
        if AddedSessionRepeat.isTaken(day, by: sessions, calendar: calendar) {
            showDayTaken(day)
            return
        }

        let computedWeek = insertionWeekIndex(for: day)

        let trimmedDayLabel = dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        // A label the lifter typed is theirs; a blank one gets the next free "Extra Session N" of this block.
        let normalizedDayLabel = (trimmedDayLabel?.isEmpty == false) ? trimmedDayLabel : nextAddedSessionLabel()

        let newSession = Session(
            date: day,
            status: .planned,
            readinessStars: 0,
            sessionNotes: nil,
            weekIndex: computedWeek,
            dayLabel: normalizedDayLabel,
            items: [],
            completedAt: nil
        )

        newSession.meso = activeMesoBlock

        modelContext.insert(newSession)

        do {
            try modelContext.save()
            Haptics.success()
            print("✅ Added session on \(day) (week \(computedWeek))")
            showAddSessionSheet = false
        } catch {
            addSessionErrorMessage = "Save failed: \(error)"
            showAddSessionError = true
            print("⚠️ Failed to save session: \(error)")
        }
    }

    private func showDayTaken(_ day: Date) {
        addSessionErrorMessage = "A session already exists on \(day.formatted(date: .abbreviated, time: .omitted))."
        showAddSessionError = true
    }

    /// Repeat: the named session again on `date`, from its latest version.
    private func repeatSession(_ option: AddedSessionRepeat.Option, on date: Date) {
        do {
            try AddedSessionRepeat.create(option, on: date, week: insertionWeekIndex(for: date), meso: activeMesoBlock, in: modelContext)
            Haptics.success()
            showAddSessionSheet = false
        } catch AddedSessionRepeat.RepeatError.dayTaken {
            showDayTaken(date)
        } catch {
            addSessionErrorMessage = "Save failed: \(error)"
            showAddSessionError = true
        }
    }

    /// "Extra Session", "Extra Session 2", ...: the first one this block does not have yet.
    private func nextAddedSessionLabel() -> String {
        let blockID = activeMesoBlock?.persistentModelID
        return AddedSessionLabel.next(existing: sessions.filter { $0.meso?.persistentModelID == blockID }.map(\.dayLabel))
    }

    // MARK: - Legacy: Extra Session (append-to-end)

    /// Adds an extra planned session AFTER the last scheduled session date (not "today").
    /// This prevents accidental spam duplicates on the same day.
    private func addExtraSession() {
        let calendar = Calendar.current

        // Start from the last scheduled day (or today if none)
        let lastDate = sessions.map(\.date).max() ?? Date()
        var candidate = calendar.startOfDay(for: lastDate)

        // Move forward until we find a day with no existing session
        // (so one tap = one new day)
        for _ in 0..<30 {
            candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
            let alreadyExists = sessions.contains { calendar.isDate($0.date, inSameDayAs: candidate) }
            if !alreadyExists { break }
        }

        let computedWeek = insertionWeekIndex(for: candidate)

        let newSession = Session(
            date: candidate,
            status: .planned,
            readinessStars: 0,
            sessionNotes: nil,
            weekIndex: computedWeek,
            dayLabel: nextAddedSessionLabel(),
            items: [],
            completedAt: nil
        )

        newSession.meso = activeMesoBlock

        modelContext.insert(newSession)

        do {
            try modelContext.save()
            Haptics.success()
            print("✅ Added extra session on \(candidate) (week \(computedWeek))")
        } catch {
            print("⚠️ Failed to save extra session: \(error)")
        }
    }
    
    
    // MARK: - Delete handler

    private func deletePendingSession() {
        guard let s = sessionPendingDelete else { return }

        modelContext.delete(s)

        do {
            try modelContext.save()
            SessionItemEditService.pruneSkipRecords(in: modelContext)
            Haptics.success()
        } catch {
            print("⚠️ Delete failed: \(error)")
        }

        sessionPendingDelete = nil
    }

    // MARK: - Empty State

    private var emptyStateSection: some View {
        Section {
            Text("No program scheduled yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Text("Create your first training block.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let onChangeProgram {
                Button("Create program") { onChangeProgram() }
                Text(ChangeProgramRow.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Grouping

    /// "Week 8 · Moderate (B)"; a deload week reads "Week 10 · Deload"; a block without waves reads "Week 8".
    private func weekTitle(week: Int, sessions: [Session], activeMeso: MesoBlock?) -> String {
        // Program order, not the row order: the header reads the same however the rows are sorted.
        let programOrder = ProgramWeekOrder.program(sessions)
        let meso = programOrder.first?.meso ?? activeMeso
        let labels = WaveLabels.labels(meso: meso)
        var shown: [String] = []
        for raw in programOrder.flatMap({ $0.items.compactMap(\.waveRaw) }) {
            if let text = WaveLabels.display(forRaw: raw, labels: labels, mesoName: meso?.name, isMaintenance: meso?.isMaintenance == true), !shown.contains(text) { shown.append(text) }
        }
        return shown.isEmpty ? "Week \(week)" : "Week \(week) · " + shown.joined(separator: ", ")
    }

    private struct WeekGroup: Identifiable {
        let weekIndex: Int
        let sessions: [Session]
        let title: String

        var id: Int { weekIndex }

        
    }

    // MARK: - Row view

    @ViewBuilder
    private func programRow(for session: Session, computedWeek: Int, computedDay: Int) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if let dayLabel = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !dayLabel.isEmpty {
                    Text(dayLabel)
                        .font(.headline)
                } else {
                    Text("W\(computedWeek)D\(computedDay) · \(dayName(for: session.date))")
                        .font(.headline)
                }

                Text("W\(computedWeek)D\(computedDay) · \(dayName(for: session.date))")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(ProgramListSessions.dateText(session))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text("\(session.items.count) exercise\(session.items.count == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(session.status.displayTitle)
                .font(.caption2)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(statusColor(for: session.status).opacity(0.15))
                .foregroundColor(statusColor(for: session.status))
                .clipShape(Capsule())
        }
        .padding(.vertical, 4)
    }

    // MARK: - Helpers

    private func insertionWeekIndex(for date: Date) -> Int {
        let day = Calendar.current.startOfDay(for: date)

        if let exact = visibleSessions.first(where: {
            Calendar.current.isDate($0.date, inSameDayAs: day)
        }) {
            return exact.weekIndex
        }

        let sorted = visibleSessions.sorted { $0.date < $1.date }

        if let previous = sorted.last(where: { $0.date < day }) {
            return previous.weekIndex
        }

        if let next = sorted.first(where: { $0.date > day }) {
            return next.weekIndex
        }

        return 1
    }
    
    private func dayName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateFormat = "EEEE"
        return formatter.string(from: date)
    }

    private func statusColor(for status: SessionStatus) -> Color {
        switch status {
        case .planned:     return .secondary
        case .inProgress:  return .blue
        case .completed:   return .green
        }
    }
}


/// "Inserted deload" tag and its remove action, shown in the header of a week the lifter inserted.
private struct InsertedDeloadHeader: View {
    let isInserted: Bool
    let onRemove: () -> Void

    var body: some View {
        if isInserted {
            Text("Inserted deload")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Button(action: onRemove) {
                Label("Remove inserted deload week", systemImage: "minus.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
    }
}


/// The visible way into Change Program: it re-opens the setup flow pre-filled from the profile, then asks before it
/// replaces the current meso (HomeView's confirmation).
struct ChangeProgramRow: View {
    static let title = "Change program"
    static let subtitle = "Update your goal, equipment, schedule or joints and build a new program."

    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title).font(.subheadline.bold())
                    Text(Self.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }
}

/// The Program list's sessions of the active block. Pure, so the tests read what the screen shows.
enum ProgramListSessions {
    /// The "N more are replaced by the scheduled block" count: the active block's (a maintenance block's included) planned, unlogged
    /// sessions from the scheduled start on.
    static func replacedCount(_ sessions: [Session], calendar: Calendar = .current) -> Int {
        let start = ScheduledBlockService.scheduledStart(in: sessions, calendar: calendar)
        return sessions.filter { ScheduledBlockService.isReplaced($0, scheduledStart: start, calendar: calendar) }.count
    }

    /// Under the block's name. Flexible: done out of the block's total.
    static func countText(_ block: MesoBlock?, upcoming: Int) -> String {
        if let block, block.style == .flexible {
            let h = MesoHeader.of(block)
            return "\(h.completed) of \(h.planned) sessions done"
        }
        return "\(upcoming) upcoming session\(upcoming == 1 ? "" : "s")"
    }

    /// A row's date. In a Flexible block an unstarted program session's date is only the earliest it is expected.
    static func dateText(_ session: Session) -> String {
        let date = session.date.formatted(date: .abbreviated, time: .omitted)
        return ProgramOrder.applies(to: session) && BlockReschedule.isUnstarted(session) ? "Earliest \(date)" : date
    }

    static func skippedTitle(_ count: Int) -> String { "Skipped (\(count))" }

    /// The current block's skipped sessions, in program order.
    static func skipped(_ sessions: [Session]) -> [Session] {
        sessions.filter { $0.skippedAt != nil && $0.status != .completed && $0.meso?.status == .active }.sorted(by: ProgramOrder.precedes)
    }

    /// Unfinished, not skipped sessions of the active block from today on, without the ones a scheduled block replaces.
    /// A Flexible block's are all listed, whatever their dates.
    static func activeBlockFuture(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let today0 = calendar.startOfDay(for: now)
        let start = ScheduledBlockService.scheduledStart(in: sessions, calendar: calendar)
        return sessions.filter { session in
            session.status != .completed && session.skippedAt == nil &&
            (session.date >= today0 || session.meso?.style == .flexible) &&
            session.meso?.status == .active &&
            !ScheduledBlockService.isReplaced(session, scheduledStart: start, calendar: calendar)
        }
    }
}

/// What the Undo skip question says: where the session goes, and what happens to the loads the skip moved on.
enum UndoSkipText {
    static func title(_ plan: SessionItemEditService.UndoSkipPlan) -> String {
        plan.blockedByNextStart == nil ? "Undo skip?" : "Can't undo this skip"
    }

    static func message(_ plan: SessionItemEditService.UndoSkipPlan, now: Date = Date(), calendar: Calendar = .current) -> String {
        func day(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }
        func named(_ s: Session) -> String { "\(s.dayLabel ?? "a session") (\(day(s.date)))" }
        let session = plan.session
        let name = session.dayLabel ?? "This session"
        if let start = plan.blockedByNextStart {
            return "\(name) would go to \(day(plan.date)), and the next block starts \(day(start))."
        }
        var lines: [String] = []
        if plan.laidOut {
            let same = calendar.isDate(plan.date, inSameDayAs: session.date)
            lines.append("\(name) goes \(same ? "back " : "")to \(day(plan.date)).")
            if !plan.moves.isEmpty {
                let n = plan.moves.count
                lines.append("\(n) other session\(n == 1 ? " moves" : "s move"), keeping your rest days.")
            }
        } else if let other = plan.occupant {
            lines.append("\(other.dayLabel ?? "Another session") is on \(day(session.date)), so \(name) goes to \(day(plan.date)).")
        } else {
            lines.append("\(name) goes back to \(day(plan.date)).")
        }
        if ProgramOrder.applies(to: session), let meso = session.meso {
            let first = (ProgramOrder.unfinished(in: meso) + [session]).min(by: ProgramOrder.precedes)
            lines.append(first === session ? "It is next in line." : "It takes its place in the program order again.")
        } else if calendar.startOfDay(for: plan.date) < calendar.startOfDay(for: now) {
            lines.append("That day has passed.")
        }
        if !plan.restores.isEmpty {
            lines.append("The loads the skip moved to \(plan.restores.map(named).formatted(.list(type: .and))) go back.")
        }
        if !plan.keeps.isEmpty {
            let one = plan.keeps.count == 1
            lines.append("\(plan.keeps.map(named).formatted(.list(type: .and))) \(one ? "has" : "have") been started or changed since, so \(one ? "it keeps its" : "they keep their") loads.")
        }
        if !plan.onRecord {
            lines.append("What this skip moved to later sessions isn't on record, so they stay as they are.")
        }
        return lines.joined(separator: " ")
    }
}

/// The order of one week's sessions on the Program tab.
enum ProgramWeekOrder {
    /// The rows of a Flexible block are in program order (`ProgramOrder.listed`). Otherwise by date, so a session moved later in its week lists where it now falls; the same date falls back to `programIndex`,
    /// and a session with no programIndex sorts after those that have one. Display only: the D# labels and every engine order stay on `programIndex`.
    static func rows(_ sessions: [Session]) -> [Session] {
        if sessions.first?.meso?.style == .flexible { return ProgramOrder.listed(sessions) }
        return sessions.sorted { ($0.date, $0.programIndex ?? Int.max) < ($1.date, $1.programIndex ?? Int.max) }
    }

    /// The program's own order (what the rows used before): `programIndex`, missing last, then date. The week header reads its wave labels in this order.
    static func program(_ sessions: [Session]) -> [Session] {
        sessions.sorted { ($0.programIndex ?? Int.max, $0.date) < ($1.programIndex ?? Int.max, $1.date) }
    }
}
