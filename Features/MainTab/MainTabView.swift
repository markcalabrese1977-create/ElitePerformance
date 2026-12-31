import SwiftUI
import Combine
import SwiftData

// MARK: - Main Tab View

/// Cross-screen requests that are not tied to one view: "open the Restore screen" from the welcome sheet and "open
/// onboarding again" from Today. Views observe it and consume what they own.
@MainActor
final class AppRoute: ObservableObject {
    static let shared = AppRoute()

    enum Tab: Int { case today = 0, program, history, analytics, settings }

    @Published var selectedTab: Int = Tab.today.rawValue
    /// Set by `openRestore()`, cleared by Settings once it has opened the Restore screen.
    @Published var restoreRequested = false
    /// Bumped by `openOnboarding()`; the root view shows the welcome sheet on every change.
    @Published var onboardingRequests = 0

    func openRestore() {
        selectedTab = Tab.settings.rawValue
        restoreRequested = true
    }

    func openOnboarding() { onboardingRequests += 1 }
}

struct MainTabView: View {
    @ObservedObject private var route = AppRoute.shared

    var body: some View {
        TabView(selection: $route.selectedTab) {
            TodayTabView()
                .tabItem { Label("Today", systemImage: "bolt.circle") }
                .tag(AppRoute.Tab.today.rawValue)

            HomeView()
                .tabItem { Label("Program", systemImage: "list.bullet.rectangle") }
                .tag(AppRoute.Tab.program.rawValue)

            HistoryView()
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(AppRoute.Tab.history.rawValue)

            AnalyticsView()
                .tabItem { Label("Analytics", systemImage: "chart.bar") }
                .tag(AppRoute.Tab.analytics.rawValue)

            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppRoute.Tab.settings.rawValue)
        }
    }
}

// MARK: - Today Tab

struct TodayTabView: View {
    @Environment(\.modelContext) private var context
    /// Read when this tab shows and the data has changed, never on every save while another tab or the session screen covers it.
    @StateObject private var data = TabData<TodayData>()

    @State private var showRestToday = false
    // A session missed in the last two days: Do today / Move / Skip.
    @State private var placing: OverdueRequest?
    @State private var skipping: Session?
    /// Today's session, while "Skip session" asks.
    @State private var skippingToday: Session?
    // Shown once, when the lifter never chose an effort mode and every RIR they recorded is 0.
    @State private var showEffortPrompt = false
    @State private var effortPromptShown = false
    @Environment(\.scenePhase) private var scenePhase

    // No verified off-device backup for 7 days: a banner, dismissed only until tomorrow.
    @ObservedObject private var autoBackup = AutoBackupService.shared
    @State private var bannerTick = 0
    @State private var bannerBusy = false

    private var showBackupBanner: Bool {
        _ = bannerTick; _ = autoBackup.statusRevision
        return autoBackup.status.shouldShowBanner(now: Date(), hasData: data.value?.hasCompleted == true)
    }

    private struct TodayData {
        let sessions: [Session]
        let hasCompleted: Bool
        let upcoming: [Session]
        let today: Session?
        let missed: [Session]
        let unfinished: [Session]
        let scheduledLine: String?
        let next: Session?
    }

    private func read() -> TodayData {
        RecomputeCounter.count("today", context)
        let sessions = (try? context.fetch(FetchDescriptor<Session>(sortBy: [SortDescriptor(\Session.date)]))) ?? []
        RecomputeCounter.count("recentlyMissed", context)
        let rest = TodaySessions.withoutUnfinished(sessions)
        return TodayData(sessions: sessions, hasCompleted: sessions.contains { $0.status == .completed },
                         upcoming: TodaySessions.upcoming(rest), today: TodaySessions.today(rest),
                         missed: SessionItemEditService.recentlyMissed(in: sessions), unfinished: TodaySessions.unfinished(sessions),
                         scheduledLine: ScheduledBlockService.todayLine(in: sessions), next: TodaySessions.next(rest))
    }

    // A session deleted since the last read is left out, never touched.
    private var sessions: [Session] { data.value?.sessions.filter(\.isLive) ?? [] }
    private var upcomingSessions: [Session] { data.value?.upcoming.filter(\.isLive) ?? [] }
    private var todaySession: Session? { data.value?.today.flatMap { $0.isLive ? $0 : nil } }
    private var recentlyMissed: [Session] { data.value?.missed.filter(\.isLive) ?? [] }
    private var unfinishedSessions: [Session] { data.value?.unfinished.filter(\.isLive) ?? [] }
    private var nextSession: Session? { data.value?.next.flatMap { $0.isLive ? $0 : nil } }

    /// True when today has a planned (not started) session that can be pushed.
    private var canRestToday: Bool {
        todaySession.map { TodaySessions.canRest($0) } ?? false
    }

    private var canSkipToday: Bool { todaySession.map(TodaySessions.canSkip) ?? false }

    var body: some View {
        NavigationStack {
            List {
                ForEach(TodaySessions.cards(unfinished: !unfinishedSessions.isEmpty, backupBanner: showBackupBanner,
                                            noProgram: data.value != nil && sessions.isEmpty, missed: !recentlyMissed.isEmpty,
                                            scheduledLine: data.value?.scheduledLine != nil, upcoming: !upcomingSessions.isEmpty),
                        id: \.self) { card($0) }
            }
            .listStyle(.insetGrouped)
            .clearsFloatingTabBar()
            .computes(data) { read() }
            .task { await autoBackup.refreshICloudAvailability() }   // so the iCloud reason shows on a fresh launch
            .task { await presentEffortPromptWhenIdle() }
            .alert("How do you want to track effort?", isPresented: $showEffortPrompt) {
                ForEach(EffortMode.allCases, id: \.self) { mode in
                    Button(mode.title) { EffortTracking.choose(mode, in: context) }
                }
            } message: {
                Text(EffortMode.allCases.map { "\($0.title): \($0.oneLine)" }.joined(separator: "\n"))
            }
            .navigationTitle("Today")
            .sheet(isPresented: $showRestToday) {
                if let meso = todaySession?.meso {
                    RestTodayFlow(meso: meso, onFinish: { showRestToday = false })
                }
            }
            .sheet(item: $placing) { request in
                OverdueMoveFlow(request: request, onFinish: { placing = nil })
            }
            .alert(NothingLoggedText.title, isPresented: Binding(get: { skippingToday != nil }, set: { if !$0 { skippingToday = nil } })) {
                Button(NothingLoggedText.skip, role: .destructive) {
                    if let s = skippingToday {
                        do { try SessionItemEditService.skipUnlogged(s, in: context) } catch { print("Failed to skip the session: \(error)") }
                    }
                    skippingToday = nil
                }
                Button(NothingLoggedText.goBack, role: .cancel) { skippingToday = nil }
            } message: {
                Text(NothingLoggedText.message)
            }
            .alert("Skip this session?", isPresented: Binding(get: { skipping != nil }, set: { if !$0 { skipping = nil } })) {
                Button("Skip", role: .destructive) {
                    if let s = skipping { try? SessionItemEditService.skip(s, in: context) }
                    skipping = nil
                }
                Button("Cancel", role: .cancel) { skipping = nil }
            } message: {
                Text(NothingLoggedText.message)
            }
        }
    }

    /// One card of Today. Which are shown, and in what order, is `TodaySessions.cards`.
    @ViewBuilder private func card(_ card: TodaySessions.Card) -> some View {
        switch card {
        case .unfinished:
            Section(header: Text("Unfinished")) {
                ForEach(unfinishedSessions) { session in
                    NavigationLink {
                        SessionView(session: session)
                    } label: {
                        SessionSummaryRow(session: session, scheduled: false)
                    }
                    .accessibilityIdentifier("unfinishedCard")
                }
            }
        case .backupBanner:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(autoBackup.iCloudAvailability == .available ? "No verified iCloud backup in the last 7 days" : "iCloud backups are unavailable",
                          systemImage: "exclamationmark.icloud")
                        .font(.subheadline.bold())
                    Text(autoBackup.iCloudAvailability.explanation.map { $0 + " Your training history lives only on this device until a backup reaches iCloud." }
                         ?? "Your training history lives only on this device until a backup reaches iCloud. Check Settings → Backup.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    // The buttons sit in a row when they fit, one under the other when they do not (iPhone SE width,
                    // accessibility text sizes: a row squeezed "Use local backups only" into a column of single letters).
                    ViewThatFits(in: .horizontal) {
                        HStack { bannerButtons }
                        VStack(alignment: .leading) { bannerButtons }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)
            }
        // Closing the welcome sheet (or a failed setup) leaves no program: Today offers the way back in.
        case .noProgram:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No program yet")
                        .font(.headline)
                    Text("Answer a few questions and get a program built for your schedule and equipment.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Set up your program") { AppRoute.shared.openOnboarding() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 4)
            }
        case .missed:
            Section(header: Text("Missed")) {
                ForEach(recentlyMissed) { session in
                    OverdueSessionCard(session: session, onPlace: { placing = $0 }, onSkip: { skipping = $0 })
                }
            }
        case .scheduledLine:
            if let line = data.value?.scheduledLine {
                Section {
                    Text(line).font(.footnote).foregroundStyle(.orange)
                }
            }
        case .session:
            Section {
                headerCard
            }
        case .upcoming:
            Section(header: Text("Upcoming")) {
                ForEach(upcomingSessions) { session in
                    NavigationLink {
                        SessionView(session: session)
                    } label: {
                        SessionSummaryRow(session: session, scheduled: TodaySessions.isScheduled(session))
                    }
                }
            }
        }
    }

    /// Polls (cancelled when Today leaves the screen) until nothing else is presented, then raises the effort prompt once.
    private func presentEffortPromptWhenIdle() async {
        while !Task.isCancelled && !effortPromptShown {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            let profile = (try? context.fetch(FetchDescriptor<UserProfile>()))?.first
            let needs = EffortTracking.needsModePrompt(profile: profile, in: context)
            if !needs { return }
            if EffortTracking.canPresentPrompt(
                needsPrompt: needs, shownThisLaunch: effortPromptShown, sceneActive: scenePhase == .active,
                nothingPresented: PresentationProbe.nothingPresented(), restoreInProgress: RestoreActivity.inProgress,
                healthKitRequesting: HealthKitAuthorizationCoordinator.shared.isPresentingRequest) {
                effortPromptShown = true
                showEffortPrompt = true
                return
            }
        }
    }

    @ViewBuilder private var bannerButtons: some View {
        Button(bannerBusy ? "Backing up…" : "Back up now") {
            bannerBusy = true
            Task {
                _ = await autoBackup.backUpNow(container: context.container)
                bannerBusy = false
                bannerTick += 1
            }
        }
        .disabled(bannerBusy)
        if autoBackup.iCloudAvailability != .available {
            Button("Use local backups only") {
                autoBackup.status.localOnly = true
                bannerTick += 1
            }
        }
        Button("Dismiss") {
            autoBackup.status.dismissBannerForToday(now: Date())
            bannerTick += 1
        }
    }

    private func secondaryAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon)
                Text(title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.subheadline)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color(.systemGray6))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Header / Up Next Card

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Elite Performance")
                    .font(.headline)

                if let session = todaySession {
                    if let dayLabel = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !dayLabel.isEmpty {
                        Text(dayLabel)
                            .font(.subheadline)
                            .fontWeight(.semibold)
                    }

                    Text(session.weekDayLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("No session planned for today")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let session = todaySession {
                TodaySessionCard(session: session)
            } else if let next = nextSession {
                Text(TodaySessions.nextLine(next))
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("todayNextLine")
            } else {
                Text("Tap on a future session to start planning your week.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if canRestToday || canSkipToday {
                HStack(spacing: 8) {
                    if canRestToday { secondaryAction("Rest today", icon: "bed.double") { showRestToday = true } }
                    if canSkipToday { secondaryAction(NothingLoggedText.skip, icon: "forward.end") { skippingToday = todaySession } }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.systemBackground))
                .shadow(radius: 4, y: 2)
        )
    }
}

// MARK: - Today Session Card

struct TodaySessionCard: View {
    let session: Session

    private var exercisesText: String {
        let count = session.items.count
        if count == 0 {
            return "No exercises yet"
        } else if count == 1 {
            return "1 exercise"
        } else {
            return "\(count) exercises"
        }
    }

    private enum Mode {
        case start
        case recap
    }

    private var mode: Mode {
        switch session.status {
        case .planned, .inProgress: return .start
        case .completed: return .recap
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Today's Session")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundColor(.secondary)

            if let dayLabel = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !dayLabel.isEmpty {
                Text(dayLabel)
                    .font(.headline)
            }

            (TodaySessions.earliestText(session).map { Text($0) } ?? Text(session.date, style: .date))
                .font(.subheadline)
                .foregroundColor(.secondary)

            Text(exercisesText)
                .font(.subheadline)
                .foregroundColor(.secondary)

            HStack {
                Spacer()
                if mode == .start {
                    NavigationLink {
                        SessionView(session: session)
                    } label: {
                        Text("Start Session")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    NavigationLink {
                        SessionView(session: session)
                    } label: {
                        Text("View Session")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.secondarySystemBackground))
        )
    }
}

// MARK: - Session Summary Row (Upcoming list)

struct SessionSummaryRow: View {
    let session: Session
    /// A session of the scheduled block (not started yet): tagged "Scheduled".
    var scheduled = false

    private var exercisesText: String {
        let count = session.items.count
        if count == 0 {
            return "No exercises yet"
        } else if count == 1 {
            return "1 exercise"
        } else {
            return "\(count) exercises"
        }
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if let dayLabel = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !dayLabel.isEmpty {
                    Text(dayLabel)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                }

                Text(ProgramListSessions.dateText(session))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(exercisesText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(scheduled ? "Scheduled" : session.status.displayTitle)
                .font(.caption2)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background((scheduled ? Color.orange : statusColor).opacity(0.15))
                .foregroundColor(scheduled ? .orange : statusColor)
                .clipShape(Capsule())
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch session.status {
        case .planned:    return .secondary
        case .inProgress: return .blue
        case .completed:  return .green
        }
    }
}

// MARK: - Overdue (missed) planned sessions

/// What the lifter asked to do with a missed session; opens `OverdueMoveFlow`.
struct OverdueRequest: Identifiable {
    let session: Session
    let toToday: Bool
    var id: PersistentIdentifier { session.persistentModelID }
}

/// Text for the overdue surfaces. Pure, so the tests read the same strings the screens show.
enum OverdueText {
    static func weekday(_ d: Date) -> String { d.formatted(.dateTime.weekday(.abbreviated)) }
    static func day(_ d: Date) -> String { d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }

    /// "Missed Tue" (Today card) - the W#D# label rides along as the subtitle.
    static func title(_ s: Session) -> String { "Missed \(weekday(s.date))" }
    static func subtitle(_ s: Session) -> String { "\(s.dayLabel ?? "Session") · \(s.weekDayLabel)" }
    static let prompt = "Do today, move, or skip"
    static func rowTitle(_ s: Session) -> String { "\(day(s.date)) · \(s.dayLabel ?? "Session") · \(s.weekDayLabel)" }
    static func missedRow(_ n: Int) -> String { "Missed (\(n))" }
    /// The same footer as Rest today (one string, so the two sheets cannot drift).
    static let footer = RestTodayModel.footer

    /// The same move list as Rest today: the placed session, then every session it pushes to the next free day.
    static func moveLines(_ plan: SessionItemEditService.SlidePlan) -> [String] { RestTodayModel.moveLines(plan) }

    static func refusalText(_ refusal: SessionItemEditService.SlideRefusal) -> String { RestTodayModel.refusalText(refusal) }

    static func errorText(_ error: SessionItemEditService.SlideError) -> String {
        switch error {
        case .refused(let r): return refusalText(r) + " Nothing was changed."
        case .planStale: return "The schedule changed since the preview. Nothing was changed - review the updated preview."
        case .verificationFailed: return "The change would alter this lift's history order, so nothing was written."
        case .saveFailed: return "The change couldn't be saved, so nothing was written."
        }
    }
}

/// Three ways out of a missed session. Compact enough for a 375-pt screen: the buttons wrap under each other when they do not fit.
struct OverdueActions: View {
    let session: Session
    let onPlace: (OverdueRequest) -> Void
    let onSkip: (Session) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(alignment: .leading, spacing: 8) { buttons }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    @ViewBuilder private var buttons: some View {
        Button("Do today") { onPlace(OverdueRequest(session: session, toToday: true)) }
            .buttonStyle(.borderedProminent)
        Button("Move") { onPlace(OverdueRequest(session: session, toToday: false)) }
        Button("Skip", role: .destructive) { onSkip(session) }
    }
}

/// The card on Today for a session missed in the last two days.
struct OverdueSessionCard: View {
    let session: Session
    let onPlace: (OverdueRequest) -> Void
    let onSkip: (Session) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(OverdueText.title(session))
                .font(.caption).fontWeight(.semibold).foregroundStyle(.orange)
            Text(OverdueText.subtitle(session))
                .font(.headline)
            Text(OverdueText.prompt)
                .font(.subheadline).foregroundStyle(.secondary)
            OverdueActions(session: session, onPlace: onPlace, onSkip: onSkip)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("overdueCard")
    }
}

/// Preview and confirm for Do today / Move: the same shape as the Rest-today screen.
struct OverdueMoveFlow: View {
    @Environment(\.modelContext) private var modelContext

    let request: OverdueRequest
    let onFinish: () -> Void

    @State private var date = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var errorMessage: String?

    private var target: Date { request.toToday ? Date() : date }

    var body: some View {
        let plan = SessionItemEditService.planPlaceOverdue(request.session, on: target, context: modelContext)
        NavigationStack {
            Form {
                if !request.toToday {
                    Section {
                        DatePicker("Move to", selection: $date, in: Calendar.current.startOfDay(for: Date())..., displayedComponents: .date)
                    }
                }
                if let refusal = plan.refusal {
                    Section { Text(OverdueText.refusalText(refusal)).foregroundStyle(.secondary) }
                } else {
                    Section {
                        if !plan.pushed.isEmpty { Text(RestTodayModel.moveHeading(plan)).font(.callout).foregroundStyle(.secondary) }
                        ForEach(Array(OverdueText.moveLines(plan).enumerated()), id: \.offset) { _, l in Text(l) }
                        if let end = RestTodayModel.blockEndLine(plan) { Text(end).font(.callout) }
                    } header: {
                        Text(request.toToday ? "Do it today" : "Move it")
                    } footer: {
                        Text(plan.relaid ? RestTodayModel.flexibleFooter : OverdueText.footer)
                    }
                    if !plan.warnings.isEmpty {
                        Section("Heads up") {
                            ForEach(Array(RestTodayModel.warningLines(plan).enumerated()), id: \.offset) { _, w in
                                Text(w).font(.callout).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if let errorMessage { Section { Text(errorMessage).foregroundStyle(.red) } }
            }
            .navigationTitle(request.toToday ? "Do today" : "Move session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onFinish) }
                // A refused plan has nothing to confirm: Cancel is the one way out (pick another day and Move comes back).
                if plan.refusal == nil { ToolbarItem(placement: .confirmationAction) {
                    Button(request.toToday ? "Do today" : "Move") {
                        do {
                            try SessionItemEditService.applySlide(plan, in: modelContext)
                            onFinish()
                        } catch let e as SessionItemEditService.SlideError {
                            errorMessage = OverdueText.errorText(e)
                        } catch {
                            errorMessage = "The change couldn't be saved, so nothing was written."
                        }
                    }
                    .disabled(!plan.isApplicable)
                } }
            }
        }
    }
}

/// The Program tab's collapsed row for sessions missed more than two days ago.
struct MissedSessionsRow: View {
    let sessions: [Session]
    let onPlace: (OverdueRequest) -> Void
    let onSkip: (Session) -> Void

    var body: some View {
        DisclosureGroup(OverdueText.missedRow(sessions.count)) {
            ForEach(sessions) { s in
                VStack(alignment: .leading, spacing: 6) {
                    Text(OverdueText.rowTitle(s)).font(.subheadline)
                    OverdueActions(session: s, onPlace: onPlace, onSkip: onSkip)
                }
                .padding(.vertical, 4)
            }
        }
        .accessibilityIdentifier("missedRow")
    }
}


/// Which sessions Today and Upcoming show. The active block's sessions (plus the unfinished ones left on the block just archived, from
/// today up to the new block's start); when no active block has sessions, every session. A block scheduled ahead (`.draft`) is in neither:
/// it appears here only once it is active. Pure, so it can be tested with a clock.
enum TodaySessions {
    /// The active block's sessions, plus unfinished sessions of the block just archived that fall between today and the new block's start
    /// (the next-block flow keeps the old block running until then). A skipped session is never shown: the lifter, or a block change, took
    /// it off the plan, and it stays in its block only as history.
    static func activeBlockSessions(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let todayStart = calendar.startOfDay(for: now)
        // While a block is scheduled, the active block's sessions from its start day on are replaced by it: shown once, as Scheduled.
        let scheduledStart = ScheduledBlockService.scheduledStart(in: sessions, calendar: calendar)
        let activeSessions = sessions.filter {
            $0.meso?.status == .active && $0.skippedAt == nil && !ScheduledBlockService.isReplaced($0, scheduledStart: scheduledStart, calendar: calendar)
        }
        let activeMesoStartDate = sessions.filter { $0.meso?.status == .active }.compactMap { $0.meso?.startDate }.min() ?? now
        let carryOverSessions = sessions.filter {
            $0.meso?.status == .archived &&
            $0.skippedAt == nil &&
            $0.status != .completed &&
            $0.date >= todayStart &&
            $0.date < activeMesoStartDate
        }
        return (activeSessions + carryOverSessions).sorted { $0.date < $1.date }
    }

    /// With no active block at all, everything except skipped sessions and a block still waiting to start.
    static func visible(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let active = activeBlockSessions(sessions, now: now, calendar: calendar)
        return active.isEmpty ? sessions.filter { $0.skippedAt == nil && $0.meso?.status != .draft } : active
    }

    /// The sessions of the scheduled block (status draft), which Upcoming shows labelled "Scheduled". Never Today.
    static func scheduled(_ sessions: [Session]) -> [Session] {
        sessions.filter { $0.meso?.status == .draft && $0.meso?.isMaintenance != true && $0.skippedAt == nil }
    }

    static func isScheduled(_ session: Session) -> Bool { session.meso?.status == .draft }

    /// A session of the active block when that block is followed in program order.
    static func isFlexible(_ session: Session) -> Bool { session.meso?.status == .active && session.meso?.style == .flexible }

    static func upcoming(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let todayStart = calendar.startOfDay(for: now)
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart)!
        // Flexible: everything of the block still to do but the one Today shows, in program order, whatever its date.
        let list = visible(sessions, now: now, calendar: calendar)
        if list.contains(where: isFlexible) {
            let shown = today(sessions, now: now, calendar: calendar)?.persistentModelID
            let block = list.filter { isFlexible($0) && $0.status != .completed && $0.persistentModelID != shown }
            let others = (list.filter { !isFlexible($0) } + scheduled(sessions)).filter { $0.date >= tomorrowStart }
            return ProgramOrder.listed(block) + others.sorted { $0.date < $1.date }
        }
        return (visible(sessions, now: now, calendar: calendar) + scheduled(sessions))
            .filter { $0.date >= tomorrowStart }
            .sorted { $0.date < $1.date }
    }

    /// The cards of Today. `session` is the one with today's (or the next) session.
    enum Card: CaseIterable { case unfinished, backupBanner, noProgram, missed, scheduledLine, session, upcoming }

    /// The cards shown, top to bottom, on Fixed and Flexible alike: an unfinished session comes before everything, the warnings included.
    static func cards(unfinished: Bool, backupBanner: Bool, noProgram: Bool, missed: Bool, scheduledLine: Bool, upcoming: Bool) -> [Card] {
        let shown: [Card: Bool] = [.unfinished: unfinished, .backupBanner: backupBanner, .noProgram: noProgram, .missed: missed,
                                   .scheduledLine: scheduledLine, .session: true, .upcoming: upcoming]
        return Card.allCases.filter { shown[$0] == true }
    }

    /// Sessions of any block that was started (not a scheduled one) left unfinished on an earlier day, oldest first.
    static func unfinished(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        sessions.filter { $0.meso?.status != .draft && $0.isUnfinished(asOf: now, calendar: calendar) }.sorted { $0.date < $1.date }
    }

    /// What the rest of Today is worked out from: an unfinished session has its own card, so it is not also today's or upcoming.
    static func withoutUnfinished(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> [Session] {
        let open = Set(unfinished(sessions, now: now, calendar: calendar).map(\.persistentModelID))
        return open.isEmpty ? sessions : sessions.filter { !open.contains($0.persistentModelID) }
    }

    static func today(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> Session? {
        let todayStart = calendar.startOfDay(for: now)
        let todayEnd = calendar.date(byAdding: .day, value: 1, to: todayStart)!
        let list = visible(sessions, now: now, calendar: calendar)
        let dated = { (s: Session) in s.date >= todayStart && s.date < todayEnd }
        guard list.contains(where: isFlexible) else { return list.first(where: dated) }
        // Flexible: the session under way; else one the lifter added for today; else the next one in the program, whatever its date.
        let open = list.filter { isFlexible($0) && $0.status != .completed }
        return ProgramOrder.listed(open.filter { $0.status == .inProgress || $0.hasLoggedSet }).first
            ?? open.first { $0.isAddedByLifter && dated($0) }
            ?? open.filter { ProgramOrder.applies(to: $0) && BlockReschedule.isUnstarted($0) }.min(by: ProgramOrder.precedes)
    }

    /// Rest today moves the sessions dated today: it is offered only when the one shown is. A Flexible block can show one dated another day.
    static func canRest(_ session: Session, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        session.status == .planned && session.meso != nil && calendar.isDate(session.date, inSameDayAs: now)
    }

    /// "Skip session" is offered for today's session only while nothing is logged in it.
    static func canSkip(_ session: Session) -> Bool {
        session.status != .completed && session.skippedAt == nil && !session.hasLoggedSet
    }

    /// The first planned session after today, active block or scheduled: what "Next: Push A, Fri Dec 11" names.
    static func next(_ sessions: [Session], now: Date = Date(), calendar: Calendar = .current) -> Session? {
        upcoming(sessions, now: now, calendar: calendar).first { $0.status == .planned }
    }

    static func nextLine(_ session: Session) -> String {
        let day = session.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return "Next: \(session.dayLabel ?? "Session"), \(isEarliestOnly(session) ? "earliest " : "")\(day)"
    }

    /// An unstarted program session of a Flexible block: its date is only the earliest it is expected.
    private static func isEarliestOnly(_ session: Session) -> Bool { ProgramOrder.applies(to: session) && BlockReschedule.isUnstarted(session) }

    /// Today's card date for such a session; nil for any other, which shows its date as it is.
    static func earliestText(_ session: Session) -> String? {
        isEarliestOnly(session) ? "Earliest \(session.date.formatted(date: .long, time: .omitted))" : nil
    }
}
