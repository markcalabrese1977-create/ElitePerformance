//
//  SessionView.swift
//  ElitePerformance
//

import SwiftUI
import SwiftData
import UIKit
import Combine
import CoreData

// MARK: - Root Session Screen

/// Root Session screen.
///
/// Normal usage in the app:
/// ```swift
/// NavigationLink {
///     SessionView(session: session)
/// } label: { ... }
/// ```
struct SessionView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.loadUnit) private var loadUnitEnv
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var viewModel: SessionScreenViewModel
    @State private var hasDisabledIdleTimer = false
    @AppStorage(AppStateBridge.warmupHiddenKey) private var isWarmupHidden = false
    // Unified sheet state (swap / recap / history / note / add)
    @State private var activeSheet: ActiveSheet?
    @State private var pendingAddedExerciseForPropagation: (exerciseId: String, exerciseName: String)?
    @State private var showAddExercisePropagationDialog = false
    /// Settings > "Ask how I'm feeling" (nil = on).
    private var asksReadiness: Bool { (try? modelContext.fetch(FetchDescriptor<UserProfile>()).first)?.asksReadinessOn ?? true }
    /// The card's "Last" line per exerciseId ("Last A: 315 x 5, 6, 5, 5") — computed once when the screen loads.
    @State private var lastLetterCaptions: [String: String] = [:]
    /// Collapsing a finished exercise is manual: nothing folds by itself when the last set is logged. "Collapse" on a finished card
    /// folds that one, "Collapse done" at the top folds every finished one, a tapped summary row (or "Show all") opens them again.
    /// Per-view state, never stored.
    @State private var collapsedDone: Set<UUID> = []
    /// The Finish step's readiness question (shown before the recap when nothing was answered).
    @State private var showFinishReadiness = false
    @State private var finishReadinessContinues = false
    /// Finish with no set logged: "Nothing was logged. Skip this session?"
    @State private var showNothingLogged = false
    /// "Skip remaining sets and finish", asked first.
    @State private var showSkipRemaining = false
    /// "Use Y from now on?": found at finish, asked once the recap has gone, one pair at a time.
    @State private var swapOffers: [RepeatedSwap] = []
    @State private var askingSwap: RepeatedSwap?
    @State private var swapFailure: String?
    /// A swap picked for an exercise with logged sets, held until the lifter agrees to lose them.
    @State private var pendingSwap: (index: Int, replacement: CatalogExercise, question: String)?

    private func swap(_ index: Int, to replacement: CatalogExercise) {
        viewModel.swapExercise(at: index, with: replacement, context: modelContext)
        viewModel.persist(using: modelContext)
        activeSheet = nil
    }

    private func askNextSwap() {
        guard askingSwap == nil, !swapOffers.isEmpty else { return }
        askingSwap = swapOffers.removeFirst()
    }

    /// After the alert has closed: the next one is put up on a later turn.
    private func askNextSwapLater() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            askNextSwap()
        }
    }

    private func useFromNowOn(_ offer: RepeatedSwap) {
        guard let meso = viewModel.session.meso else { return }
        do {
            try SessionItemEditService.apply(offer.plan(in: meso, context: modelContext, now: SessionScreenViewModel.clock()), in: modelContext)
            askNextSwapLater()
        } catch let error as SessionItemEditService.ReplaceError {
            let message = ReplaceExerciseModel.ApplyFailure(error: error).message
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                swapFailure = message
            }
        } catch {
            print("Failed to replace the exercise: \(error)")
        }
    }

    private func keepThePlan(_ offer: RepeatedSwap) {
        guard let meso = viewModel.session.meso else { return }
        do { try offer.decline(in: meso, context: modelContext) } catch { print("Failed to keep the answer: \(error)") }
        askNextSwapLater()
    }

    /// Flexible, before a session's first set: "Lower C was yesterday. Start anyway?" and the log it holds back.
    @State private var startQuestion: (question: String, log: () -> Void)?

    private func askingFirst(_ exerciseID: UUID, _ setIndex: Int, _ log: @escaping () -> Void) {
        if let question = viewModel.startQuestion(exerciseID: exerciseID, setIndex: setIndex, context: modelContext) {
            startQuestion = (question, log)
        } else {
            log()
        }
    }
    @Environment(\.dismiss) private var dismiss

    // MARK: - Initializers

    init(viewModel: SessionScreenViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    /// Opening a session by itself (History). A completed session is never asked; a planned, unstarted one is, like on every other path.
    init(session: Session) {
        _viewModel = StateObject(wrappedValue: SessionScreenViewModel(session: session))
    }

    init() {
        _viewModel = StateObject(wrappedValue: .mock)
    }

    // MARK: - Body

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header

                if viewModel.shouldShowReadinessRow(asks: asksReadiness) {
                    ReadinessRow(viewModel: viewModel, context: modelContext)
                } else if viewModel.shouldShowReadinessSummary(asks: asksReadiness) {
                    ReadinessSummaryLine(viewModel: viewModel)
                }
                if viewModel.shouldShowReducedToggle {
                    ReducedSessionToggle(viewModel: viewModel, context: modelContext)
                }

                // ✅ Warm-up card (toggle hide/show)
                if let first = viewModel.exercises.first {
                    VStack(spacing: 8) {
                        HStack {
                            Text("Warm-up")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button {
                                isWarmupHidden.toggle()
                            } label: {
                                Label(
                                    isWarmupHidden ? "Show warm-up" : "Hide warm-up",
                                    systemImage: isWarmupHidden ? "chevron.down" : "chevron.up"
                                )
                                .labelStyle(.iconOnly)
                                .font(.caption)
                                .padding(6)
                            }
                            .background(Color.black.opacity(0.05))
                            .clipShape(Circle())
                            .accessibilityLabel(isWarmupHidden ? "Show warm-up" : "Hide warm-up")
                        }

                        if !isWarmupHidden {
                            WarmupCardView(
                                sessionKey: warmupSessionKey,
                                firstExerciseName: first.name,
                                firstExercisePlannedLoad: (first.sets.first?.plannedLoad ?? 0) > 0
                                    ? first.sets.first?.plannedLoad
                                    : nil,
                                rounding: warmupRounding(for: first.name),
                                unit: warmupUnit
                            )
                        }
                    }
                }

                if viewModel.isSessionComplete {
                    completionBanner
                }

                if viewModel.exercises.contains(where: \.isCollapsible) {
                    HStack {
                        Spacer()
                        let finished = Set(viewModel.exercises.filter(\.isCollapsible).map(\.id))
                        let anyOpen = DoneCollapse.anyOpen(finished: finished, collapsed: collapsedDone)
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                collapsedDone = DoneCollapse.toggledAll(finished: finished, collapsed: collapsedDone)
                            }
                        } label: {
                            Label(anyOpen ? "Collapse done" : "Show all",
                                  systemImage: anyOpen ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                                .font(.caption)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.blue)
                        .accessibilityIdentifier("collapseDoneToggle")
                    }
                }

                ForEach(Array(viewModel.exercises.enumerated()), id: \.element.id) { index, exercise in
                    SessionExerciseCardView(
                        exercise: exercise,
                        lastLetterCaption: lastLetterCaptions[exercise.exerciseId],
                        isCollapsed: exercise.isCollapsible && collapsedDone.contains(exercise.id),
                        onToggleCollapsed: { [exerciseId = exercise.id] in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if collapsedDone.contains(exerciseId) { collapsedDone.remove(exerciseId) } else { collapsedDone.insert(exerciseId) }
                            }
                        },
                        onLoadChanged: { setIndex, text in
                            viewModel.updateActualLoad(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                text: text
                            )
                        },
                        onRepsChanged: { setIndex, text in
                            viewModel.updateActualReps(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                text: text
                            )
                        },
                        onRIRChanged: { setIndex, text in
                            viewModel.updateActualRIR(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                text: text
                            )
                        },
                        onRPToggled: { setIndex, isOn in
                            viewModel.updateRestPauseToggle(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                isOn: isOn
                            )
                        },
                        onRPPatternChanged: { setIndex, text in
                            viewModel.updateRestPausePattern(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                text: text
                            )
                        },
                        onDropSetToggled: { [exerciseId = exercise.id] setIndex, isOn in
                            viewModel.updateDropSetToggle(
                                exerciseID: exerciseId,
                                setIndex: setIndex,
                                isOn: isOn
                            )
                        },
                        onDropSetLoadChanged: { [exerciseId = exercise.id] setIndex, dropIndex, text in
                            viewModel.updateDropSetLoad(
                                exerciseID: exerciseId,
                                setIndex: setIndex,
                                dropIndex: dropIndex,
                                text: text
                            )
                        },
                        onDropSetRepsChanged: { [exerciseId = exercise.id] setIndex, dropIndex, text in
                            viewModel.updateDropSetReps(
                                exerciseID: exerciseId,
                                setIndex: setIndex,
                                dropIndex: dropIndex,
                                text: text
                            )
                        },
                        onDropSetAdded: { [exerciseId = exercise.id] setIndex in
                            viewModel.addDropSet(
                                exerciseID: exerciseId,
                                setIndex: setIndex
                            )
                        },
                        onLogTapped: { setIndex in
                            askingFirst(exercise.id, setIndex) {
                                viewModel.handleSetLogged(
                                    exerciseID: exercise.id,
                                    setIndex: setIndex,
                                    context: modelContext
                                )
                            }
                        },
                        onSkipTapped: { setIndex, reason in
                                                    viewModel.skipSet(
                                                        exerciseID: exercise.id,
                                                        setIndex: setIndex,
                                                        reason: reason,
                                                        context: modelContext
                                                    )
                                                },
                                                onPumpRated: { setIndex, rating in
                                                    viewModel.setPumpRating(
                                                        exerciseID: exercise.id,
                                                        setIndex: setIndex,
                                                        rating: rating,
                                                        context: modelContext
                                                    )
                                                },
                                                onEditTapped: { setIndex in
                            viewModel.editSet(
                                exerciseID: exercise.id,
                                setIndex: setIndex,
                                context: modelContext
                            )
                        },
                        onEditSaved: { setIndex in
                            askingFirst(exercise.id, setIndex) { viewModel.saveEditedSet(exerciseID: exercise.id, setIndex: setIndex, context: modelContext) }
                        },
                        onEditCancelled: { setIndex in
                            viewModel.cancelEditSet(exerciseID: exercise.id, setIndex: setIndex)
                        },
                        onSwapTapped: { [exerciseIndex = index] in
                            activeSheet = .swap(SwapTarget(exerciseIndex: exerciseIndex))
                        },
                        onHistoryTapped: { [exerciseId = exercise.exerciseId, exerciseName = exercise.name] in
                            activeSheet = .history(exerciseId: exerciseId, exerciseName: exerciseName)
                        },
                        onNoteTapped: { [exerciseId = exercise.exerciseId, exerciseName = exercise.name] in
                            activeSheet = .note(exerciseId: exerciseId, exerciseName: exerciseName)
                        },
                        onSessionNoteTyped: { [exerciseId = exercise.id] text in
                            viewModel.noteTyped(exerciseID: exerciseId, text: text)
                        },
                        onSessionNoteChanged: { text in
                            viewModel.setSessionNote(exerciseID: exercise.id, text: text, context: modelContext)
                        },
                        onAddSetTapped: { [exerciseId = exercise.id] in
                            viewModel.addSet(toExerciseID: exerciseId, context: modelContext)
                        },
                        onBodyweightSettingsTapped: {
                            activeSheet = .settings
                        }
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .keyboardDismissal()   // set entry: load (decimal pad), reps / RIR (number pads)
        .navigationTitle(viewModel.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {

                // ✅ Session Complete → Recap → finish (carry-forward + History + Apple Health)
                Button {
                    requestFinish()
                } label: {
                    Label("Complete", systemImage: "checkmark.circle")
                }
                .disabled(!viewModel.isSessionComplete)
                .accessibilityLabel("Complete session")

                // Add exercise
                Button {
                    activeSheet = .addExercise
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add exercise")
            }
        }
        .safeAreaInset(edge: .bottom) {
            if viewModel.isSessionComplete {
                SessionCompleteBar(
                    isEnabled: true,
                    onComplete: { requestFinish() }
                )
            } else if viewModel.canSkipRemaining {
                skipRemainingBar
            }
        }
        .onAppear {
            // A program load on another tab can delete the session this screen was left open on: leave, without reading it.
            guard viewModel.session.isLive else { dismiss(); return }
            disableIdleTimerIfNeeded()
            viewModel.refreshFromSession()
            // Once per appearance (not per body evaluation): history is fixed while the screen is open.
            lastLetterCaptions = viewModel.lastLetterCaptions(context: modelContext)
        }
        .onDisappear(perform: restoreIdleTimerIfNeeded)
        .onDisappear { viewModel.flushDrafts() }
        // Leaving a field (any field on the screen) stores what was typed in it.
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) { _ in viewModel.flushDrafts() }
        // An exercise that stops being finished (a set was added) opens again, and stays open until it is collapsed by hand.
        .onChange(of: viewModel.exercises.filter(\.isCollapsible).map(\.id)) { ids in
            collapsedDone = DoneCollapse.pruned(finished: Set(ids), collapsed: collapsedDone)
        }
        .onChange(of: isWarmupHidden) { hidden in
            AppStateBridge.setWarmupHidden(hidden, in: modelContext)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                viewModel.refreshFromSession()
            } else {
                viewModel.leaveForeground(context: modelContext)
            }
        }
        // A unit switch (Settings) re-reads the screen: every load text is shown in the new unit.
        .onChange(of: loadUnitEnv) { _ in
            viewModel.refreshFromSession()
            lastLetterCaptions = viewModel.lastLetterCaptions(context: modelContext)
        }
        .sheet(item: $activeSheet, onDismiss: askNextSwap) { sheet in
            sheetView(for: sheet)
        }
        .sheet(isPresented: $showFinishReadiness, onDismiss: {
            guard finishReadinessContinues else { return }
            finishReadinessContinues = false
            activeSheet = .recap(viewModel.buildRecap(using: modelContext))
        }) {
            ReadinessFinishSheet(viewModel: viewModel, context: modelContext) {
                finishReadinessContinues = true
                showFinishReadiness = false
            }
        }
        .alert(startQuestion?.question ?? "", isPresented: Binding(get: { startQuestion != nil }, set: { if !$0 { startQuestion = nil } }),
               presenting: startQuestion) { asked in
            Button("Start anyway") { asked.log() }
            Button("Cancel", role: .cancel) { }
        }
        .alert(LogRefusalText.title, isPresented: Binding(get: { viewModel.logRefusal != nil }, set: { if !$0 { viewModel.logRefusal = nil } }),
               presenting: viewModel.logRefusal) { _ in
            Button("OK", role: .cancel) { }
        } message: { reason in
            Text(reason)
        }
        .modifier(RepeatedSwapAlerts(asking: $askingSwap, failure: $swapFailure,
                                     sessions: { viewModel.remainingSessions(for: $0, context: modelContext) },
                                     yes: useFromNowOn, no: keepThePlan, dismissedFailure: askNextSwapLater))
        .alert(UnfinishedText.title, isPresented: $showSkipRemaining) {
            Button(UnfinishedText.confirm) {
                viewModel.skipRemainingSets(context: modelContext)
                requestFinish()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(UnfinishedText.message(open: viewModel.openSetCount))
        }
        .alert(NothingLoggedText.title, isPresented: $showNothingLogged) {
            Button(NothingLoggedText.skip, role: .destructive) {
                do {
                    try viewModel.finish(using: modelContext)      // nothing logged: applies the skip
                    dismiss()
                } catch {
                    print("Failed to skip the session: \(error)")
                }
            }
            Button(NothingLoggedText.goBack, role: .cancel) { }
        } message: {
            Text(NothingLoggedText.message)
        }
        .confirmationDialog(
            "Added \(pendingAddedExerciseForPropagation?.exerciseName ?? "exercise")",
            isPresented: $showAddExercisePropagationDialog,
            titleVisibility: .visible
        ) {
            Button("Apply to future \(propagationWeekdayName) sessions") {
                guard let pending = pendingAddedExerciseForPropagation else { return }
                viewModel.propagateAddedExerciseForward(
                    exerciseId: pending.exerciseId,
                    context: modelContext
                )
                pendingAddedExerciseForPropagation = nil
            }

            Button("Keep this session only") {
                pendingAddedExerciseForPropagation = nil
            }

            Button("Cancel", role: .cancel) { }
        }
    }

    
    
    /// Finish: a session with nothing logged is asked about first (skip it or go back). Else an unanswered readiness question is asked first (before the recap is built and the completion written); then the recap.
    private func requestFinish() {
        if viewModel.finishWouldSkip(using: modelContext) {
            showNothingLogged = true
        } else if viewModel.shouldAskReadinessAtFinish(asks: asksReadiness) {
            finishReadinessContinues = false
            viewModel.markReducedOffered()
            showFinishReadiness = true
        } else {
            activeSheet = .recap(viewModel.buildRecap(using: modelContext))
        }
    }

    // MARK: - Sheets

    @ViewBuilder
    private func sheetView(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .addExercise:
            ExercisePickerList(
                mode: .add,
                onSelect: { catalogExercise in
                    viewModel.addExercise(catalogExercise, context: modelContext)
                    activeSheet = nil

                    // "Apply to future sessions" only exists where it can act: it copies the new item's prescription into
                    // every later same-day session, which propagation refuses on a wave block (it would flatten the
                    // A/B/C undulation). Offering it there was a button that did nothing.
                    guard viewModel.addedExerciseCanPropagate else { return }
                    pendingAddedExerciseForPropagation = (
                        exerciseId: catalogExercise.id,
                        exerciseName: catalogExercise.name
                    )
                    showAddExercisePropagationDialog = true
                },
                onCancel: {
                    activeSheet = nil
                }
            )

        case .swap(let target):
            ExercisePickerList(
                mode: .swap(currentExerciseId: viewModel.exercises[target.exerciseIndex].exerciseId,
                            currentName: viewModel.exercises[target.exerciseIndex].name,
                            footer: ReplaceExerciseModel.todayInSessionNote),
                onSelect: { catalogExercise in
                    if let question = viewModel.swapQuestion(at: target.exerciseIndex) {
                        pendingSwap = (target.exerciseIndex, catalogExercise, question)
                    } else {
                        swap(target.exerciseIndex, to: catalogExercise)
                    }
                },
                onCancel: { activeSheet = nil }
            )
            .alert(SwapConfirmText.title, isPresented: Binding(get: { pendingSwap != nil }, set: { if !$0 { pendingSwap = nil } }),
                   presenting: pendingSwap) { pending in
                Button(SwapConfirmText.confirm, role: .destructive) { swap(pending.index, to: pending.replacement) }
                Button("Cancel", role: .cancel) { }
            } message: { pending in
                Text(pending.question)
            }

        case .recap(let recap):
            SessionRecapSheet(
                recap: recap,
                effortNote: viewModel.lifterEffortNote(using: modelContext),
                readinessLine: viewModel.readinessRecapLine,
                onDone: {
                    do {
                        let first = viewModel.session.status != .completed
                        try viewModel.finish(using: modelContext, recap: recap)
                        if first { swapOffers = RepeatedSwap.offers(after: viewModel.session, context: modelContext, now: SessionScreenViewModel.clock()) }
                    } catch {
                        print("Failed to finish the session: \(error)")
                    }
                    activeSheet = nil
                },
                onBack: { activeSheet = nil }      // nothing was finished: the session is still in progress
            )
            // Finish is Done or nothing: a swipe cannot leave the recap.
            .interactiveDismissDisabled()

        case .history(let exerciseId, let exerciseName):
            ExerciseHistorySheet(
                            exerciseId: exerciseId,
                            exerciseName: exerciseName,
                            currentWave: viewModel.currentWaveLabel,
                            onClose: { activeSheet = nil }
                        )
                        .presentationDetents([.large])
                        .presentationDragIndicator(.hidden)

        case .note(let exerciseId, let exerciseName):
            ExerciseNoteSheet(
                exerciseId: exerciseId,
                exerciseName: exerciseName,
                onClose: { activeSheet = nil }
            )

        case .settings:
            SettingsView()
        }
    }

    // MARK: - Idle Timer

    private func disableIdleTimerIfNeeded() {
        guard !hasDisabledIdleTimer else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        hasDisabledIdleTimer = true
    }

    private func restoreIdleTimerIfNeeded() {
        guard hasDisabledIdleTimer else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        hasDisabledIdleTimer = false
    }

    // MARK: - Header / Banner

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(viewModel.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Text(viewModel.sessionSummary)
                .font(.footnote)
                .foregroundStyle(.secondary)

            Text(coachCue)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .italic()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var coachCue: String {
        let maxSets = viewModel.exercises.map(\.targetSets).max() ?? 3
        return maxSets >= 4
            ? "Complete the planned working sets with clean execution. Extra sets are supportive, not mandatory."
            : "Complete the planned working sets with clean execution and stable effort."
    }

    private var warmupSessionKey: String {
        let raw = "\(viewModel.title)_\(viewModel.subtitle)"
        return raw
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: "")
    }

    /// The lifter's unit, for the warm-up ramp rounding.
    private var warmupUnit: LoadUnit {
        (try? modelContext.fetch(FetchDescriptor<UserProfile>()).first?.loadUnit) ?? .lb
    }

    private func warmupRounding(for exerciseName: String) -> WarmupCardView.LoadRounding {
        let n = exerciseName.lowercased()
        if n.contains("dumbbell") || n.contains("db") { return .dumbbell }
        if n.contains("cable") || n.contains("machine") { return .machine }
        return .barbell
    }

    private var propagationWeekdayName: String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateFormat = "EEEE"
        return formatter.string(from: viewModel.sessionDate)
    }
    
    /// A session left unfinished on an earlier day: close it without opening every card.
    private var skipRemainingBar: some View {
        VStack(spacing: 10) {
            Divider()
            Button { showSkipRemaining = true } label: {
                Text(UnfinishedText.button)
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("skipRemainingAndFinish")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .background(.ultraThinMaterial)
    }

    private var completionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.headline)
                .foregroundStyle(.green)

            VStack(alignment: .leading, spacing: 2) {
                Text("Workout complete")
                    .font(.subheadline)
                    .fontWeight(.semibold)

                Text(completionSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                requestFinish()
            } label: {
                Text("Recap")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.1))
                    .foregroundStyle(.blue)
                    .clipShape(Capsule())
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.green.opacity(0.12))
        )
    }
    private var completionSubtitle: String {
        let allExercises = viewModel.exercises
        let totalPlanned = allExercises.reduce(0) { $0 + $1.targetSets + $1.topCount }
        let totalCompleted = allExercises.reduce(0) { total, ex in
            total + ex.sets.filter { ex.isPlannedRow($0) && $0.status == .completed }.count
        }
        let totalSkipped = allExercises.reduce(0) { total, ex in
            total + ex.sets.filter { ex.isPlannedRow($0) && $0.status.isAnySkip }.count
        }

        if totalSkipped == 0 {
            return "All \(totalPlanned) planned sets logged. Nice work."
        } else if totalCompleted == 0 {
            return "\(totalSkipped) set\(totalSkipped == 1 ? "" : "s") skipped."
        } else {
            return "\(totalCompleted) of \(totalPlanned) sets logged, \(totalSkipped) skipped."
        }
    }
}

// MARK: - Sheet Routing

/// Which sheet is currently being shown from the Session screen.
private enum ActiveSheet: Identifiable {
    typealias ID = String

    case swap(SwapTarget)
    case recap(SessionRecap)
    case history(exerciseId: String, exerciseName: String)
    case note(exerciseId: String, exerciseName: String)
    case addExercise
    case settings

    var id: String {
        switch self {
        case .swap(let target):
            return "swap-\(target.id)"
        case .recap(let recap):
            return "recap-\(recap.id)"
        case .history(let exerciseId, _):
            return "history-\(exerciseId)"
        case .note(let exerciseId, _):
            return "note-\(exerciseId)"
        case .addExercise:
            return "add-exercise"
        case .settings:
            return "settings"
        }
    }
}

/// Helper used for the swap sheet.
private struct SwapTarget {
    let id = UUID()
    let exerciseIndex: Int
}

// MARK: - Exercise Card

/// One card per exercise: header and set-by-set plan + actual logging.
private struct SessionExerciseCardView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var profiles: [UserProfile]
    let exercise: UISessionExercise
    /// Last same-letter performance caption; nil hides the line.
    let lastLetterCaption: String?
    /// A finished exercise shows as one summary row; tapping it (or the Collapse row of an expanded one) toggles.
    let isCollapsed: Bool
    let onToggleCollapsed: () -> Void

    let onLoadChanged: (_ setIndex: Int, _ text: String) -> Void
    let onRepsChanged: (_ setIndex: Int, _ text: String) -> Void
    let onRIRChanged: (_ setIndex: Int, _ text: String) -> Void
    let onRPToggled: (_ setIndex: Int, _ isOn: Bool) -> Void
    let onRPPatternChanged: (_ setIndex: Int, _ text: String) -> Void
    let onDropSetToggled: (_ setIndex: Int, _ isOn: Bool) -> Void
    let onDropSetLoadChanged: (_ setIndex: Int, _ dropIndex: Int, _ text: String) -> Void
    let onDropSetRepsChanged: (_ setIndex: Int, _ dropIndex: Int, _ text: String) -> Void
    let onDropSetAdded: (_ setIndex: Int) -> Void

    let onLogTapped: (_ setIndex: Int) -> Void
    let onSkipTapped: (_ setIndex: Int, _ reason: SetFeedback) -> Void
    let onPumpRated: (_ setIndex: Int, _ rating: PumpRating) -> Void
    let onEditTapped: (_ setIndex: Int) -> Void
    let onEditSaved: (_ setIndex: Int) -> Void
    let onEditCancelled: (_ setIndex: Int) -> Void

    let onSwapTapped: () -> Void
    let onHistoryTapped: () -> Void
    let onNoteTapped: () -> Void
    let onSessionNoteTyped: (_ text: String) -> Void
    let onSessionNoteChanged: (_ text: String) -> Void
    let onAddSetTapped: () -> Void
    let onBodyweightSettingsTapped: () -> Void

    // MARK: - Coach v5 (ProgressionEngine) helpers

    private var isBodyweightExercise: Bool {
        let descriptor = FetchDescriptor<CustomExercise>()
        let customExercises = (try? modelContext.fetch(descriptor)) ?? []
        return ExerciseCatalog.isBodyweight(exerciseId: exercise.exerciseId, customExercises: customExercises)
    }

    private var userProfile: UserProfile? {
        let descriptor = FetchDescriptor<UserProfile>()
        return try? modelContext.fetch(descriptor).first
    }

    private var repRange: RepRange {
        if let min = exercise.repMin, let max = exercise.repMax {
            return RepRange(min: min, max: max)
        }
        return RepRangeRulebook.range(
            forExerciseId: exercise.exerciseId,
            exerciseName: exercise.name
        )
    }

    private var topRepRange: RepRange {
        if let lo = exercise.topRepMin, let hi = exercise.topRepMax { return RepRange(min: lo, max: max(lo, hi)) }
        return repRange
    }

    private var todayDetailLine: String {
        let parts = exercise.detail.components(separatedBy: " · ")

        let weekText = parts.indices.contains(0) ? parts[0] : "Week \(exercise.weekIndex)"
        let muscleText = parts.indices.contains(1) ? parts[1] : nil
        let setsText = "\(exercise.targetSets) sets"

        // Key on the wave-correct rep range (repMin/repMax), not plannedReps/targetReps
        // which can be stale from a prior wave's carry-forward. Flag the top as the goal.
        let repsText: String
        if repRange.min != repRange.max {
            repsText = "\(repRange.min)–\(repRange.max) reps · goal \(repRange.max)"
        } else {
            repsText = "\(repRange.min) reps"
        }

        // The effort aim is not on this line: every set row shows its own ("… · aim: Solid").
        return EffortTracking.joined([weekText, muscleText, setsText, repsText])
    }

    private var hasExerciseNote: Bool {
        ExerciseNoteLookup.hasNote(exerciseId: exercise.exerciseId, in: modelContext)
    }

    private var noteIconName: String {
        hasExerciseNote ? "note.text" : "note"
    }

    private var executionNoteLine: String? {
        NoteFields(intensifier: exercise.intensifierNotes, prescription: exercise.prescriptionNotes).displayedWithLabel
    }

    private func shouldShowSet(_ set: UISessionSet) -> Bool {
        if exercise.isPlannedRow(set) {
            return true
        }

        let hasActualWork = (set.actualReps ?? 0) > 0 || (set.actualLoad ?? 0) > 0
        let wasSkipped = set.status == .skipped

        return hasActualWork || wasSkipped
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var headerText: some View {
            VStack(alignment: .leading, spacing: 2) {
                Text(exercise.name)
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                EffortTracking.styledText(todayDetailLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let lastLetterCaption {
                    Text(lastLetterCaption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if UserProfile.isProgressionExempt(exerciseId: exercise.exerciseId, profile: profiles.first) {
                    Text("Fixed load")
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundStyle(.orange)
                }

                if let executionNoteLine {
                    Text(executionNoteLine)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .italic()
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }

    /// The small controls cap at XXXL so the cluster is never wider than the narrowest phone's card.
    private var headerControls: some View {
            HStack(spacing: 8) {
                Text("\(exercise.targetSets) sets")
                    .font(.caption)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Button(action: onNoteTapped) {
                    Image(systemName: noteIconName)
                        .font(.caption)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .background(Color.black.opacity(0.05))
                .clipShape(Circle())
                .accessibilityLabel(hasExerciseNote ? "View note" : "Add note")

                Button(action: onHistoryTapped) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .background(Color.black.opacity(0.05))
                .clipShape(Circle())

                Button(action: onSwapTapped) {
                    Text("Swap")
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.blue.opacity(0.12))
                        .foregroundColor(.blue)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .fixedSize(horizontal: true, vertical: false)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    @ViewBuilder
    var body: some View {
        if isCollapsed {
            collapsedRow
        } else {
            fullCard
        }
    }

    /// One row for a finished exercise: check, name, "3 sets · 135 × 10·9·8" (or "skipped"). Tap expands.
    private var collapsedRow: some View {
        Button(action: onToggleCollapsed) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    // Accessibility sizes: the summary gets the full card width under the name, never a narrow column beside the check.
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            collapsedName
                            Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                        }
                        collapsedSummaryText
                        collapsedCoachText
                    }
                } else {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            collapsedName
                            collapsedSummaryText
                            collapsedCoachText
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color(.systemBackground)).shadow(radius: 2, y: 1))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green.opacity(0.4), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(exercise.name), \(exercise.collapsedSummary). \(exercise.coachMessage.trimmingCharacters(in: .whitespacesAndNewlines)) Done. Double tap to expand.")
        .accessibilityIdentifier("collapsedExercise")
    }

    private var collapsedName: some View {
        Text(exercise.name)
            .font(.subheadline)
            .fontWeight(.semibold)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The coach's verdict for the finished exercise stays on the folded row.
    @ViewBuilder private var collapsedCoachText: some View {
        let note = exercise.coachMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty {
            Text(note)
                .font(.caption)
                .foregroundStyle(.blue)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("collapsedCoachNote")
        }
    }

    private var collapsedSummaryText: some View {
        Text(exercise.collapsedSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var fullCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The title column and the controls (sets / note / history / Swap) are laid out by Dynamic Type, never by content:
            // from XXXL up the controls drop BELOW the title, so the card can never be pushed wider than the screen.
            if dynamicTypeSize >= .xxxLarge {
                VStack(alignment: .leading, spacing: 8) {
                    headerText
                    headerControls
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    headerText
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                    headerControls
                }
            }

            HStack {
                Spacer()

                Button(action: onAddSetTapped) {
                    Label("Add Set", systemImage: "plus")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.green.opacity(0.12))
                        .foregroundColor(.green)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(exercise.targetSets >= 6)
                .opacity(exercise.targetSets >= 6 ? 0.5 : 1.0)
            }

            VStack(spacing: 6) {
                let firstUnloggedIndex = exercise.displaySets.first {
                    shouldShowSet($0) && !($0.status == .completed || $0.status.isAnySkip)
                }?.index
                ForEach(exercise.displaySets) { set in
                    if shouldShowSet(set) {
                        SessionSetRowView(
                            uiSet: set,
                            repRange: set.isTop ? topRepRange : repRange,
                            isExtraSet: set.index > exercise.targetSets && !set.isTop,
                            isBodyweightExercise: isBodyweightExercise,
                            isCompoundLift: RIREntry.isCompound(exercise.exerciseId),
                            showsEffortExplanation: set.index == firstUnloggedIndex,
                            bodyWeight: userProfile?.bodyWeight,
                            onBodyweightSettingsTapped: onBodyweightSettingsTapped,
                            onLoadChanged: { text in
                                onLoadChanged(set.index, text)
                            },
                            onRepsChanged: { text in
                                onRepsChanged(set.index, text)
                            },
                            onRIRChanged: { text in
                                onRIRChanged(set.index, text)
                            },
                            onRPToggled: { isOn in
                                onRPToggled(set.index, isOn)
                            },
                            onRPPatternChanged: { text in
                                onRPPatternChanged(set.index, text)
                            },
                            onDropSetToggled: { isOn in
                                onDropSetToggled(set.index, isOn)
                            },
                            onDropSetLoadChanged: { dropIndex, text in
                                onDropSetLoadChanged(set.index, dropIndex, text)
                            },
                            onDropSetRepsChanged: { dropIndex, text in
                                onDropSetRepsChanged(set.index, dropIndex, text)
                            },
                            onDropSetAdded: {
                                onDropSetAdded(set.index)
                            },
                            onLog: {
                                onLogTapped(set.index)
                            },
                            onSkip: { reason in
                                                            onSkipTapped(set.index, reason)
                                                        },
                                                        onPumpRated: { rating in
                                                            onPumpRated(set.index, rating)
                                                        },
                                                        onEdit: {
                                                            onEditTapped(set.index)
                                                        },
                                                        onEditSave: {
                                                            onEditSaved(set.index)
                                                        },
                                                        onEditCancel: {
                                                            onEditCancelled(set.index)
                                                        }
                        )
                    }
                }
            }

            SessionNoteField(text: exercise.sessionNote, onTyping: onSessionNoteTyped, onCommit: onSessionNoteChanged)

            if !exercise.coachMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(exercise.coachMessage)
                    .font(.caption)
                    .foregroundStyle(.blue)
                    .padding(.top, 4)
            }

            if exercise.isCollapsible {
                Button(action: onToggleCollapsed) {
                    Label("Collapse", systemImage: "chevron.up")
                        .font(.caption)
                        .fontWeight(.semibold)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.blue)
                .accessibilityIdentifier("collapseExercise")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(.systemBackground))
                .shadow(radius: 4, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(exercise.isComplete ? Color.green.opacity(0.4) : Color.clear, lineWidth: 1)
        )
    }
}
// MARK: - Set Row

private struct SessionSetRowView: View {
    @Environment(\.loadUnit) private var unit
    /// The layout of a set row is picked from the text size (and, for the one-line-or-two cases, the width), never from what a
    /// row contains, so every row on a screen lays out the same way and logging a set never shifts the next one.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var isAccessibilityText: Bool { dynamicTypeSize.isAccessibilitySize }
    let uiSet: UISessionSet
    let repRange: RepRange
    /// A row past the planned set count: shown as an extra set, with no suggested load.
    var isExtraSet: Bool = false
    let isBodyweightExercise: Bool
    /// Compound lifts record RIR with one tap on a 0–4 chip (never pre-filled); other lifts keep the optional number field.
    var isCompoundLift: Bool = false
    /// True only on the card's first unlogged set, so the RIR explanation appears once per exercise.
    var showsEffortExplanation: Bool = true
    let bodyWeight: Double?
    let onBodyweightSettingsTapped: () -> Void

    let onLoadChanged: (String) -> Void
    let onRepsChanged: (String) -> Void
    let onRIRChanged: (String) -> Void
    let onRPToggled: (Bool) -> Void
    let onRPPatternChanged: (String) -> Void
    let onDropSetToggled: (Bool) -> Void
    let onDropSetLoadChanged: (_ dropIndex: Int, _ text: String) -> Void
    let onDropSetRepsChanged: (_ dropIndex: Int, _ text: String) -> Void
    let onDropSetAdded: () -> Void


    let onLog: () -> Void
    let onSkip: (_ reason: SetFeedback) -> Void
    let onPumpRated: (_ rating: PumpRating) -> Void
    let onEdit: () -> Void
    let onEditSave: () -> Void
    let onEditCancel: () -> Void

    private var isLocked: Bool {
            (uiSet.status == .completed || uiSet.status.isAnySkip) && !uiSet.isEditing
        }

    private func formattedWeight(_ value: Double) -> String {
        LoadFormatter(unit: unit).compact(value)
    }

    @ScaledMetric(relativeTo: .callout) private var chipSize: CGFloat = 30
    @ScaledMetric(relativeTo: .body) private var optionalRIRWidth: CGFloat = 78
    @ScaledMetric(relativeTo: .body) private var loadFieldWidth: CGFloat = 72
    @ScaledMetric(relativeTo: .body) private var repsFieldWidth: CGFloat = 52

    private var loadField: some View {
        VStack(alignment: .leading, spacing: 2) {
                    Text("Load")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if isBodyweightExercise {
                        if let bodyWeight, bodyWeight > 0 {
                            Text("BW (\(formattedWeight(bodyWeight)) \(unit.label))")
                                .font(.caption)
                                .fontWeight(.semibold)
                        } else {
                            Button(action: onBodyweightSettingsTapped) {
                                Text("BW — set in Settings")
                                    .font(.caption2)
                                    .foregroundStyle(.blue)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        TextField("0", text: Binding(
                            get: { uiSet.actualLoadText },
                            set: { onLoadChanged($0) }
                        ))
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: loadFieldWidth)
                        .selectsAllOnFocus()
                        .disabled(isLocked)
                        .opacity(isLocked ? 0.6 : 1.0)
                    }
                }
    }

    private var repsField: some View {
        VStack(alignment: .leading, spacing: 2) {
                    Text("Reps")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("0", text: Binding(
                        get: { uiSet.actualRepsText },
                        set: { onRepsChanged($0) }
                    ))
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: repsFieldWidth)
                    .selectsAllOnFocus()
                    .disabled(isLocked)
                    .opacity(isLocked ? 0.6 : 1.0)
                }
    }

    @AppStorage(EffortTracking.mirrorKey) private var effortRaw: String = ""
    private var effortMode: EffortMode { EffortMode(rawValue: effortRaw) ?? .detailed }

    @ViewBuilder private var rirField: some View {
        switch effortMode {
        case .off:
            EmptyView()
        case .simple where !isCompoundLift:
            EmptyView()     // isolation lifts are judged on reps alone: no effort input (an old logged value is kept, not shown as a choice)
        case .simple:
            VStack(alignment: .leading, spacing: 2) {
                Text("How hard was it?")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Group {
                if isAccessibilityText {
                    VStack(alignment: .leading, spacing: 4) { simpleButtons }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { simpleButtons }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) { simpleButtons(range: 0..<2) }
                            HStack(spacing: 4) { simpleButtons(range: 2..<4) }
                        }
                        VStack(alignment: .leading, spacing: 4) { simpleButtons }
                    }
                }
                }
                .opacity(isLocked ? 0.6 : 1.0)
            }
        case .detailed:
            detailedRIRField
        }
    }

    @ViewBuilder private var simpleButtons: some View { simpleButtons(range: 0..<EffortTracking.simpleChoices.count) }

    @ViewBuilder private func simpleButtons(range: Range<Int>) -> some View {
        ForEach(Array(EffortTracking.simpleChoices[range]), id: \.rir) { choice in
            let selected = uiSet.actualRIR == choice.rir
            Button {
                guard !isLocked else { return }
                onRIRChanged(selected ? "" : "\(choice.rir)")
            } label: {
                VStack(spacing: 1) {
                    Text(choice.label)
                        .font(.callout.weight(.semibold))
                    Text(choice.hint)
                        .font(.caption2)
                        .opacity(0.8)
                }
                .fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(selected ? Color.accentColor : Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(selected ? Color.white : Color.primary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(choice.label), \(choice.hint)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private var detailedRIRField: some View {
        VStack(alignment: .leading, spacing: 2) {
                    Text(isCompoundLift ? "RIR (tap one)" : "RIR")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if isCompoundLift {
                        HStack(spacing: 4) {
                            ForEach(RIREntry.chipValues, id: \.self) { value in
                                let selected = uiSet.actualRIR == value
                                Button {
                                    guard !isLocked else { return }
                                    onRIRChanged(selected ? "" : "\(value)")
                                } label: {
                                    Text("\(value)")
                                        .font(.callout.weight(.semibold))
                                        .frame(width: min(chipSize, 52), height: min(chipSize, 52))
                                        .background(selected ? Color.accentColor : Color.secondary.opacity(0.15), in: Circle())
                                        .foregroundStyle(selected ? Color.white : Color.primary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("RIR \(value)")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        .opacity(isLocked ? 0.6 : 1.0)
                    } else {
                        // Only what the lifter typed is text; the plan's number is a greyed placeholder, never a logged value.
                        TextField("–", text: Binding(
                            get: { uiSet.actualRIR.map { "\($0)" } ?? "" },
                            set: { onRIRChanged($0) }
                        ))
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: optionalRIRWidth)
                        .selectsAllOnFocus()
                        .accessibilityLabel("RIR, optional")
                        .accessibilityHint("Reps you could still have done. Leave empty to skip.")
                        .disabled(isLocked)
                        .opacity(isLocked ? 0.6 : 1.0)
                    }
                }
        // A logged isolation set with no RIR shows nothing (no label, no dash), but keeps its space so the row does not shift.
        .opacity(!isCompoundLift && isLocked && uiSet.actualRIR == nil ? 0 : 1)
        .accessibilityHidden(!isCompoundLift && isLocked && uiSet.actualRIR == nil)
    }

    /// The one-line RIR explanation: BELOW the inputs row (never inside it, so it cannot change how Load / Reps / RIR lay out),
    /// on the card's first unlogged set only.
    private var effortExplanationLine: some View {
        Text("RIR = reps you could still have done; 0 = nothing left")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Log / Pump / Skip (or Save / Cancel): one line when it fits, one under another when it does not. `AnyLayout` swaps the
    /// container, so the SAME buttons stack (wrapping the whole HStack in a VStack never did).
    private func actionLayout(_ stacked: Bool) -> AnyLayout {
        stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 16))
    }

    @ViewBuilder private func actionBar(stacked: Bool) -> some View {
        let layout = actionLayout(stacked)
                if uiSet.isEditing {
                    layout {
                        Button("Save") { onEditSave() }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.blue.opacity(0.2), in: Capsule())
                            .foregroundStyle(.blue)
                            .buttonStyle(.plain)
                        Button("Cancel") { onEditCancel() }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .buttonStyle(.plain)
                    }
                } else {
                layout {
                    Button(action: {
                        guard !isLocked else { return }
                        onLog()
                    }) {
                        switch uiSet.status {
                                                case .completed:
                                                    Text("Done")
                                                        .font(.caption)
                                                        .lineLimit(1)
                                                        .fixedSize()
                                                        .fontWeight(.semibold)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(Color.green.opacity(0.2))
                                                        .foregroundStyle(.green)
                                                        .clipShape(Capsule())
                                                case _ where uiSet.status.isAnySkip:
                                                    Text(uiSet.status.displayLabel)
                                                        .font(.caption)
                                                        .lineLimit(1)
                                                        .fixedSize()
                                                        .fontWeight(.semibold)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(uiSet.status.displayColor.opacity(0.2))
                                                        .foregroundStyle(uiSet.status.displayColor)
                                                        .clipShape(Capsule())
                                                default:
                                                    Text("Log")
                                                        .font(.caption)
                                                        .lineLimit(1)
                                                        .fixedSize()
                                                        .fontWeight(.semibold)
                                                        .padding(.horizontal, 10)
                                                        .padding(.vertical, 6)
                                                        .background(Color.blue.opacity(0.2))
                                                        .foregroundStyle(.blue)
                                                        .clipShape(Capsule())
                                                }
                    }
                    .buttonStyle(.plain)
                                        .contextMenu {
                                            if isLocked {
                                                Button("Edit set") { onEdit() }
                                            } else {
                                                Button("Skip") { onSkip(.none) }
                                                Button("Pain") { onSkip(.pain) }
                                                Button("Soreness") { onSkip(.soreness) }
                                                Button("Disruption") { onSkip(.disruption) }
                                                Button("Fatigue") { onSkip(.fatigue) }
                                            }
                                        }

                                        if uiSet.status == .completed {
                                            Menu {
                                                Button("Not rated") { onPumpRated(.none) }
                                                Divider()
                                                ForEach(PumpRating.allCases.filter { $0 != .none }, id: \.self) { rating in
                                                    Button(rating.label) { onPumpRated(rating) }
                                                }
                                            } label: {
                                                HStack(spacing: 3) {
                                                    Image(systemName: "drop.fill")
                                                        .font(.caption)
                                                    Text(uiSet.pumpRating == .none ? "Pump" : uiSet.pumpRating.label)
                                                        .font(.caption)
                                                        .lineLimit(1)
                                                }
                                                .fixedSize()
                                                .padding(.vertical, 6)
                                                .foregroundStyle(uiSet.pumpRating == .none ? Color.secondary : Color.blue)
                                            }
                                            .buttonStyle(.borderless)
                                        }

                                        Menu {
                                            Button("Skip") { onSkip(.none) }
                                            Divider()
                                            Button {
                                                onSkip(.pain)
                                            } label: {
                                                Label("Pain", systemImage: "exclamationmark.triangle.fill")
                                            }
                                            Button {
                                                onSkip(.soreness)
                                            } label: {
                                                Label("Soreness", systemImage: "flame.fill")
                                            }
                                            Button {
                                                onSkip(.disruption)
                                            } label: {
                                                Label("Disruption", systemImage: "bolt.slash.fill")
                                            }
                                            Button {
                                                onSkip(.fatigue)
                                            } label: {
                                                Label("Fatigue", systemImage: "zzz")
                                            }
                                        } label: {
                                            Text("Skip")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .fixedSize()
                                                .padding(.vertical, 6)
                                        }
                                        .buttonStyle(.borderless)
                }
                }
    }



    private var restPauseToggle: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: Binding(get: { uiSet.usedRestPause }, set: { onRPToggled($0) }))
                .labelsHidden()
                .scaleEffect(0.85)
            Text("Rest-pause")
                .font(.caption2)
                .foregroundStyle(uiSet.usedRestPause ? Color.primary : Color.secondary)
        }
    }

    private var dropSetToggle: some View {
        HStack(spacing: 6) {
            Toggle("", isOn: Binding(get: { uiSet.usedDropSet }, set: { onDropSetToggled($0) }))
                .labelsHidden()
                .scaleEffect(0.85)
            Text("Drop set")
                .font(.caption2)
                .foregroundStyle(uiSet.usedDropSet ? Color.primary : Color.secondary)
        }
    }

    @ViewBuilder private func intensifierToggles(stacked: Bool) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 6) { restPauseToggle; dropSetToggle }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 20) { restPauseToggle; dropSetToggle; Spacer() }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {

            // Top line: Set label + status chip (locked sets only)
            HStack {
                Text(uiSet.isTop ? "Top set" : "Set \(uiSet.index)")
                    .font(.caption)
                    .fontWeight(uiSet.isTop ? .semibold : .regular)
                    .foregroundStyle(uiSet.isTop ? Color.orange : Color.secondary)
                Spacer()
                if uiSet.isEditing {
                    Text("Editing")
                        .font(.caption2).fontWeight(.semibold)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.blue.opacity(0.2)).foregroundStyle(.blue).clipShape(Capsule())
                } else if isLocked {
                                    if uiSet.status.isAnySkip {
                                        Text(uiSet.status.displayLabel)
                                            .font(.caption2)
                                            .fontWeight(.semibold)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(uiSet.status.displayColor.opacity(0.2))
                                            .foregroundStyle(uiSet.status.displayColor)
                                            .clipShape(Capsule())
                                    } else {
                                        HStack(spacing: 4) {
                                            Text("Done")
                                                .font(.caption2)
                                                .fontWeight(.semibold)
                                            if uiSet.pumpRating != .none {
                                                Text("· \(uiSet.pumpRating.label) pump")
                                                    .font(.caption2)
                                            }
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.green.opacity(0.2))
                                        .foregroundStyle(.green)
                                        .clipShape(Capsule())
                                    }
                                } else {
                    // An unlogged row reserves the status chip's exact size (invisible), at every text size, so logging a set
                    // (which shows the Done chip) does not nudge the rows below it.
                    Text("Done")
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
            }            // Set label and status chip are small chrome: capped at XXXL so the chip can never push the row wider than the card.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)

            // PLAN / SUGGESTED line
            Text(isExtraSet
                 ? UISessionSet.extraSetLabel(repRange: repRange, rir: uiSet.plannedRIR)
                 : "\(uiSet.isTop ? "TOP SET" : (uiSet.plannedLoad > 0 ? "SUGGESTED" : "PLAN")) \(uiSet.plannedDescription(with: repRange, isBodyweight: isBodyweightExercise))")
                .font(.caption)
                .italic()   // the plan reads differently from what was logged
                .foregroundStyle(!isExtraSet && uiSet.plannedLoad > 0 ? Color.blue.opacity(0.8) : Color.secondary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)

            // ACTUAL inputs row: the three inputs get the whole width; at the largest text sizes RIR drops under Load/Reps.
            // Every input has a fixed (Dynamic-Type-scaled) width, so which layout fits depends only on the text size and the
            // screen width, never on a row's contents: all rows on a screen pick the same one.
            if isAccessibilityText {
                VStack(alignment: .leading, spacing: 8) {
                    loadField
                    repsField
                    rirField
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .bottom, spacing: 8) { loadField; repsField; rirField; Spacer(minLength: 0) }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .bottom, spacing: 8) { loadField; repsField; Spacer(minLength: 0) }
                        rirField
                    }
                }
            }

            // A loadable lift with no load yet: the prompt sits right under the Load field, on the first unlogged set only. It is
            // derived from the row (never written into the exercise's notes), so it disappears the moment a load is typed.
            if showsEffortExplanation && !isLocked && !isExtraSet && !isBodyweightExercise && uiSet.plannedLoad <= 0
                && uiSet.actualLoadText.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(PlaceholderRefresh.noRecentHistoryNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("noRecentHistoryPrompt")
            }

            if effortMode == .detailed && !isLocked && showsEffortExplanation { effortExplanationLine }

            // Log / Skip / Pump / Edit live on their own line UNDER the inputs, so no label is squeezed into a narrow column.
            // Labels never wrap mid-word (fixedSize); if the line cannot fit, the actions stack vertically instead.
            if isAccessibilityText {
                actionBar(stacked: true)
            } else {
                ViewThatFits(in: .horizontal) {
                    actionBar(stacked: false)
                    actionBar(stacked: true)
                }
            }

            // Intensifier toggles row. When the set is logged it is hidden but KEEPS ITS SPACE, so logging a set never moves
            // the rows below it (the next set's Log button stays where the thumb is).
            do {
                Group {
                    if isAccessibilityText {
                        intensifierToggles(stacked: true)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            intensifierToggles(stacked: false)
                            intensifierToggles(stacked: true)
                        }
                    }
                }
                .padding(.top, 2)
                .opacity(isLocked ? 0 : 1)
                .allowsHitTesting(!isLocked)
                .accessibilityHidden(isLocked)
            }

            // RP pattern field (shown when toggle is on)
            if uiSet.usedRestPause {
                TextField("RP pattern (e.g. 10+4+3)", text: Binding(
                    get: { uiSet.restPausePattern },
                    set: { onRPPatternChanged($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .disabled(isLocked)
                .opacity(isLocked ? 0.6 : 1.0)
            }

            // Drop set inputs (shown when toggle is on)
            if uiSet.usedDropSet {
                VStack(spacing: 4) {
                    ForEach(Array(uiSet.dropSets.enumerated()), id: \.element.id) { dropIndex, drop in
                        HStack(spacing: 8) {
                            Text("Drop \(dropIndex + 1)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Load")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                TextField("0", text: Binding(
                                    get: { drop.loadText },
                                    set: { onDropSetLoadChanged(dropIndex, $0) }
                                ))
                                .keyboardType(.decimalPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 72)
                                .selectsAllOnFocus()
                                .disabled(isLocked)
                                .opacity(isLocked ? 0.6 : 1.0)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Reps")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                TextField("0", text: Binding(
                                    get: { drop.repsText },
                                    set: { onDropSetRepsChanged(dropIndex, $0) }
                                ))
                                .keyboardType(.numberPad)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 52)
                                .selectsAllOnFocus()
                                .disabled(isLocked)
                                .opacity(isLocked ? 0.6 : 1.0)
                            }

                            Spacer()
                        }
                    }

                    if !isLocked && uiSet.dropSets.count < 3 {
                        Button {
                            onDropSetAdded()
                        } label: {
                            Label("Add Drop", systemImage: "plus.circle")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                        .padding(.top, 2)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Swap Sheet



/// Sheet to pick a replacement exercise from the catalog.
/// Shows "recommended" (same primary muscle group) first, then all others.
/// The question Finish asks when no set was logged.
/// Why Log stored nothing.
enum LogRefusalText {
    static let title = "Set not logged"
    static let noLoad = "Enter a load first. Type 0 if you did it with no weight."
    static let noReps = "Enter the reps first."
}

/// Asked before a swap throws logged sets away.
enum SwapConfirmText {
    static let title = "Swap this exercise?"
    static let confirm = "Swap and remove"
    static func message(logged: Int, name: String) -> String {
        "\(logged) logged \(logged == 1 ? "set" : "sets") of \(name) will be removed."
    }
}

enum NothingLoggedText {
    static let title = "Nothing was logged. Skip this session?"
    /// Every Skip confirmation says this: Finish and Today with nothing logged, and Skip on a missed session (Today, Program).
    static let message = "It's marked as skipped, and the rest of your plan doesn't change. Skipped sessions aren't listed in History."
    static let skip = "Skip session"
    static let goBack = "Go back"
}

/// A session with logged sets, left unfinished on an earlier day.
enum UnfinishedText {
    static let button = "Skip remaining sets and finish"
    static let title = "Skip the remaining sets?"
    static let confirm = "Skip and finish"
    static func message(open: Int) -> String {
        "\(open) \(open == 1 ? "set" : "sets") not done will be marked skipped, and the session finished on its own date."
    }
}

enum RepeatedSwapText {
    static let yes = "Yes"
    static let no = "No"
    static func title(_ offer: RepeatedSwap) -> String { "Use \(offer.toName) from now on?" }
    static func message(_ offer: RepeatedSwap, sessions: Int) -> String {
        "The last two \(offer.day.map { "\($0) " } ?? "")sessions used it where the plan has \(offer.fromName). "
            + "Yes changes \(sessions) \(sessions == 1 ? "session" : "sessions") still to do."
    }
}

private struct RepeatedSwapAlerts: ViewModifier {
    @Binding var asking: RepeatedSwap?
    @Binding var failure: String?
    let sessions: (RepeatedSwap) -> Int
    let yes: (RepeatedSwap) -> Void
    let no: (RepeatedSwap) -> Void
    let dismissedFailure: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(asking.map { RepeatedSwapText.title($0) } ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                   presenting: asking) { offer in
                Button(RepeatedSwapText.yes) { yes(offer) }
                Button(RepeatedSwapText.no, role: .cancel) { no(offer) }
            } message: { offer in
                Text(RepeatedSwapText.message(offer, sessions: sessions(offer)))
            }
            .alert("Not changed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil; dismissedFailure() } }),
                   presenting: failure) { _ in
                Button("OK", role: .cancel) { }
            } message: { message in
                Text(message)
            }
    }
}

// MARK: - View Model

/// What a coach line reads from the whole history, read once per screen instead of on every Log: the sessions, each lift's sessions
/// before today, its clean count and the ratings mark. Nothing logged here can change what is kept about the days before today, and
/// the ratings mark reads this session afresh each time. A session dated before today is part of its own history, so for it nothing
/// per lift is kept. Everything is forgotten after a save the screen did not make, and when the screen reads itself back.
final class CoachHistory {
    private struct CleanKey: Hashable { let exercise: String; let wave: String?; let repMin: Int; let day: Date; let uninformative: Bool }
    private var cleanCounts: [CleanKey: Int] = [:]
    private var earlier: (upTo: Date, sessions: [Session])?
    private var all: [Session]?
    private var perLift: (day: Date, sessions: [String: [Session]])?
    private let otherSaves = OtherSaves()

    /// How often the history was walked.
    private(set) var cleanWalks = 0
    private(set) var ratingWalks = 0
    private(set) var fetches = 0
    private(set) var indexings = 0

    func forget() { cleanCounts = [:]; earlier = nil; all = nil; perLift = nil }

    /// A save of this screen's own rows: nothing kept here depends on them.
    func ownSave(_ save: () throws -> Void) rethrows { try otherSaves.ignoring(save) }

    private func forgetAfterAnotherSave() { if otherSaves.take() { forget() } }

    /// Every session, fetched once.
    func sessions(in context: ModelContext) -> [Session] {
        forgetAfterAnotherSave()
        if let all, all.allSatisfy(\.isLive) { return all }
        fetches += 1
        let fetched = (try? context.fetch(Session.everyWithItems())) ?? []
        all = fetched
        perLift = nil
        return fetched
    }

    /// All a load projection or a clean count can read for `exerciseId`: the sessions dated before today that hold the lift, in
    /// history order. For a session dated before today, every session, as it stands.
    func past(_ exerciseId: String, for session: Session, allSessions: [Session], now: Date) -> [Session] {
        forgetAfterAnotherSave()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard calendar.startOfDay(for: session.date) >= today else { return allSessions }
        if perLift?.day != today {
            indexings += 1
            var byLift: [String: [Session]] = [:]
            for s in LoadProjectionService.inHistoryOrder(allSessions) where calendar.startOfDay(for: s.date) < today {
                for lift in Set(s.items.map { ExerciseCatalog.canonicalExerciseId(for: $0.exerciseId) }) { byLift[lift, default: []].append(s) }
            }
            perLift = (today, byLift)
        }
        return perLift?.sessions[ExerciseCatalog.canonicalExerciseId(for: exerciseId)] ?? []
    }

    func ratingsUninformative(asOf session: Session, allSessions: [Session]) -> Bool {
        forgetAfterAnotherSave()
        if earlier?.upTo != session.date || earlier?.sessions.allSatisfy(\.isLive) == false {
            ratingWalks += 1
            earlier = (session.date, CoachingEngine.performedBefore(session, in: allSessions))
        }
        return CoachingEngine.lifterRatingsUninformative(asOf: session, earlier: earlier?.sessions ?? [], policy: .shipped)
    }

    func cleanCount(for item: SessionItem, in session: Session, allSessions: [Session], now: Date, ratingsUninformative: Bool) -> Int {
        forgetAfterAnotherSave()
        let today = Calendar.current.startOfDay(for: now)
        let key = CleanKey(exercise: ExerciseCatalog.canonicalExerciseId(for: item.exerciseId), wave: item.waveRaw?.lowercased(),
                           repMin: item.repMin ?? item.targetReps, day: today, uninformative: ratingsUninformative)
        let keeps = Calendar.current.startOfDay(for: session.date) >= today
        if keeps, let count = cleanCounts[key] { return count }
        cleanWalks += 1
        let count = LoadProjectionService.consecutiveCleanCount(exerciseId: item.exerciseId, waveRaw: item.waveRaw, repMin: key.repMin,
                                                                allSessions: past(item.exerciseId, for: session, allSessions: allSessions, now: now),
                                                                referenceDate: now, ratingsUninformative: ratingsUninformative)
        if keeps { cleanCounts[key] = count }
        return count
    }
}

/// Whether anything was saved other than by the screen that asks.
private final class OtherSaves: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    private var ignored = 0
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] _ in
            self?.saved()
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func saved() {
        lock.lock(); defer { lock.unlock() }
        if !(Thread.isMainThread && ignored > 0) { seen = true }
    }

    func ignoring(_ body: () throws -> Void) rethrows {
        ignored += 1
        defer { ignored -= 1 }
        try body()
    }

    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { seen = false }
        return seen
    }
}

final class SessionScreenViewModel: ObservableObject {
    /// The moment a finished session is stamped as performed (its `date` and `completedAt`). Tests pin it; the app always uses the real time.
    nonisolated(unsafe) static var clock: () -> Date = { Date() }
    // Backing SwiftData model (what we persist to)
    let session: Session

    // MARK: Readiness prompt ("How are you today?") — informational; nothing here changes a load, a set count or a decision.

    /// The x was tapped on the question: it stays hidden while this screen is open. Nothing is saved (nil stays nil).
    @Published var readinessDismissed = false
    /// "Change" was tapped on the one-line answer: the chips are open again (every tap still saves at once).
    @Published var readinessEditing = false
    /// Bumped after every write so the row re-reads the session.
    @Published private(set) var readinessRevision = 0
    /// False only for a screen that must never ask (previews). A planned, unstarted session asks on every path that opens it.
    var allowsReadinessPrompt = true

    var selectedReasons: Set<ReadinessReason> { Set(session.readinessReasons) }
    var shortOnTimeSelected: Bool { session.shortOnTime == true }
    var readinessAnswered: Bool { session.readinessReasonsRaw != nil }

    /// True once the lifter has finished the session (`finish`). Until then the row stays on the screen, whatever has been logged.
    @Published private(set) var readinessFinished = false
    /// A screen opened on a session that was already completed (History) never shows the row. Read at the first use, so a session that
    /// completes while the screen is open keeps its row until Finish.
    private lazy var openedCompleted: Bool = session.status == .completed

    private func readinessEligible(asks: Bool) -> Bool {
        allowsReadinessPrompt && asks && !openedCompleted && !readinessFinished && session.skippedAt == nil
    }

    /// The QUESTION (the chips): while the session is open and not answered (until the x is tapped), or an answer being changed.
    func shouldShowReadinessRow(asks: Bool) -> Bool {
        guard readinessEligible(asks: asks) else { return false }
        if readinessEditing { return true }
        return !readinessDismissed && !readinessAnswered
    }

    /// The ANSWER as one line ("Feeling: Normal · Change"), from the moment something is saved, until Finish. The x never hides it.
    func shouldShowReadinessSummary(asks: Bool) -> Bool {
        readinessEligible(asks: asks) && readinessAnswered && !readinessEditing
    }

    /// Finish: the row and the line go, and the answer stands as it was.
    func markReadinessFinished() { readinessFinished = true }

    // MARK: Reduced session (illness, travel): set any time before Finish; off again before Finish restores normal behaviour.

    var isReduced: Bool { session.isReduced == true }
    /// The Finish step has already offered "Reduced session" once (after Run down was chosen).
    private var reducedOffered = false

    /// The toggle stays on the screen until Finish (it does not depend on the readiness question or its setting).
    var shouldShowReducedToggle: Bool {
        allowsReadinessPrompt && !openedCompleted && !readinessFinished && session.skippedAt == nil
    }

    func setReduced(_ on: Bool, using context: ModelContext) {
        session.isReduced = on ? true : nil          // nil = normal, never false
        // The in-session coach lines follow the flag: a reduced day holds the plan, a normal one is judged again.
        refreshCoachLinesForReducedChange(using: context)
        saveReadiness(context)
    }

    /// The Finish step asks when nothing was answered (the x on the question included): before the completion is written.
    /// It also asks once when Run down was chosen and the session is not marked Reduced: the offer sits on that sheet.
    func shouldAskReadinessAtFinish(asks: Bool) -> Bool {
        if readinessEligible(asks: asks), !readinessAnswered { return true }
        if shouldShowReducedToggle, selectedReasons.contains(.runDown), !isReduced, !reducedOffered { return true }
        return false
    }

    func markReducedOffered() { reducedOffered = true }

    var readinessSummaryLine: String {
        ReadinessText.confirmationLine(reasons: session.readinessReasons, shortOnTime: shortOnTimeSelected)
    }

    private func saveReadiness(_ context: ModelContext) {
        readinessRevision += 1
        try? context.save()
    }

    /// Normal: saved at once as the empty answer; clears Stressed / Poor sleep / Run down, leaves Short on time as it is.
    func answerNormal(using context: ModelContext) {
        session.readinessReasonsRaw = []
        saveReadiness(context)
    }

    /// A reason chip: saved at once, in chip order. Turning the last one off leaves the answer as Normal (it was answered).
    func toggle(_ reason: ReadinessReason, using context: ModelContext) {
        var chosen = selectedReasons
        if chosen.contains(reason) { chosen.remove(reason) } else { chosen.insert(reason) }
        session.readinessReasonsRaw = ReadinessReason.allCases.filter { chosen.contains($0) }.map(\.rawValue)
        saveReadiness(context)
    }

    /// Short on time: saved at once; on its own it answers the question (no reasons).
    func toggleShortOnTime(using context: ModelContext) {
        session.shortOnTime = shortOnTimeSelected ? nil : true
        if session.readinessReasonsRaw == nil { session.readinessReasonsRaw = [] }
        saveReadiness(context)
    }

    /// x: hide the question, answer nothing. While changing an answer it is "Done": the saved answer stays.
    func dismissReadiness() {
        if readinessEditing { readinessEditing = false } else { readinessDismissed = true }
    }

    func beginChangingReadiness() { readinessEditing = true }

    /// The recap line for what was flagged (nil when nothing was).
    var readinessRecapLine: String? {
        let base = ReadinessText.recapLine(reasons: session.readinessReasons, shortOnTime: session.shortOnTime == true)
        guard isReduced else { return base }
        return [base, "Reduced session — the plan holds, and it's left out of progress and records."].compactMap { $0 }.joined(separator: " ")
    }

    // UI state
    @Published var title: String
    @Published var subtitle: String
    @Published var exercises: [UISessionExercise]
    /// Why the last Log or Save stored nothing (shown as an alert). Log never does nothing silently.
    @Published var logRefusal: String?
    /// The lifter's unit. Every load in this model is stored lb; only the text fields are in this unit.
    var loadUnit: LoadUnit = .lb

    var currentWaveLabel: String? {
            let wave = session.items.compactMap({ $0.waveRaw }).first
            return WaveLabels.display(forRaw: wave, meso: session.meso)
        }
    
    var sessionDate: Date {
        session.date
    }

    init(
        session: Session,
        title: String,
        subtitle: String,
        exercises: [UISessionExercise]
    ) {
        self.session = session
        self.title = title
        self.subtitle = subtitle
        self.exercises = exercises
    }

    /// Read-only: the "Last" line for each exercise of this session (`LastSameLetterPerformance.line`).
    /// Fetches once; the lookup itself is the pure `LastSameLetterPerformance`.
    func lastLetterCaptions(context: ModelContext) -> [String: String] {
        let all = (try? context.fetch(Session.everyWithItems())) ?? []
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        return LastSameLetterPerformance.captions(for: session, allSessions: all, customExercises: custom, unit: loadUnit)
    }

    // The app target builds with SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which makes this class
    // implicitly @MainActor and makes the compiler-synthesized deinit an ISOLATED deinit
    // (swift_task_deinitOnExecutor, reached through the iOS 17.6 back-deploy shim). Releasing the
    // last reference from a plain XCTest method then aborts the host (SIGABRT: "pointer being freed
    // was not allocated" in TaskLocal::StopLookupScope, via SessionScreenViewModel.__deallocating_deinit
    // -> swift_task_deinitOnExecutorMainActorBackDeploy). Verified with swiftc 6.4 at -target
    // ios17.6: implicit deinit and @MainActor emit 2 swift_task_deinitOnExecutor references; an
    // explicit `nonisolated deinit {}` emits 0. Nothing here needs the main actor on teardown (no
    // observers, timers or tasks; only stored values and the SwiftData model reference).
    nonisolated deinit {}

    /// Reduced on: every exercise that already has a coach line reads "plan holds". Off: those lines go, and the next logged set (and the
    /// completion write) judge the exercise normally again.
    func refreshCoachLinesForReducedChange(using context: ModelContext) {
        for i in exercises.indices {
            if isReduced {
                if !exercises[i].coachMessage.isEmpty || exercises[i].sets.contains(where: { $0.status == .completed }) {
                    exercises[i].coachMessage = ReducedSession.coachLine
                }
            } else if exercises[i].coachMessage == ReducedSession.coachLine {
                exercises[i].coachMessage = ""
            }
        }
        persist(using: context)
    }

    /// The two walks over the whole history that a coach line needs, kept while the screen is open (see `CoachHistory`).
    let coachHistory = CoachHistory()

    func refreshFromSession() {
        guard session.isLive else { return }
        coachHistory.forget()  // other screens may have saved since
        flushDrafts()          // the screen is about to be read back from the store
        let refreshed = SessionScreenViewModel(session: session)
        self.title = refreshed.title
        self.subtitle = refreshed.subtitle
        self.exercises = refreshed.exercises
        self.loadUnit = refreshed.loadUnit
    }

    /// Summary line under the header.
    var sessionSummary: String {
        let setCount = exercises.map { $0.targetSets }.reduce(0, +)
        return "\(exercises.count) exercises · \(setCount) planned working sets"
    }

    /// Whether all exercises have all planned sets completed.
    /// NOTE: skipped sets DO count as satisfied (you explicitly chose to skip).
    var isSessionComplete: Bool {
        exercises.allSatisfy { $0.isComplete }
    }

    // MARK: - Set Logging Logic

    /// The question to ask before this set is logged; nil when there is none, or when the row has no reps to log.
    func startQuestion(exerciseID: UUID, setIndex: Int, context: ModelContext) -> String? {
        flushDrafts()          // Log was tapped
        guard let set = exercises.first(where: { $0.id == exerciseID })?.sets.first(where: { $0.index == setIndex }),
              refusal(for: set) == nil else { return nil }
        return BlockReschedule.startQuestion(for: session, context: context, now: Self.clock())
    }

    /// Why this row cannot be logged as it stands; nil when it can.
    private func refusal(for set: UISessionSet) -> String? {
        let typedLoad = LoadInput.storedLb(from: set.actualLoadText, unit: loadUnit, currentStoredLb: set.actualLoad ?? set.plannedLoad)
        // A planned working set with no planned load and an empty Load field waits for a load: a 0 is never logged by default.
        if set.requiresLoadEntry, typedLoad == nil, set.actualLoad == nil, set.plannedLoad <= 0 { return LogRefusalText.noLoad }
        guard let reps = Int(set.actualRepsText.trimmingCharacters(in: .whitespacesAndNewlines)), reps > 0 else { return LogRefusalText.noReps }
        return nil
    }

    /// Bodyweight as the card shows it: the saved custom exercise decides, not the copy kept in UserDefaults.
    private static func isBodyweight(_ exerciseId: String, in session: Session) -> Bool {
        let custom = (try? session.modelContext?.fetch(FetchDescriptor<CustomExercise>())) ?? []
        return ExerciseCatalog.isBodyweight(exerciseId: exerciseId, customExercises: custom)
    }

    func handleSetLogged(
        exerciseID: UUID,
        setIndex: Int,
        context: ModelContext
    ) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else {
            return
        }

        var exercise = exercises[exerciseIdx]

        guard let setIdx = exercise.sets.firstIndex(where: { $0.index == setIndex }) else {
            return
        }

        var set = exercise.sets[setIdx]

        let parsedLoad = LoadInput.storedLb(from: set.actualLoadText, unit: loadUnit,
                                            currentStoredLb: set.actualLoad ?? set.plannedLoad)
        let parsedReps = Int(set.actualRepsText.trimmingCharacters(in: .whitespacesAndNewlines))

        if let reason = refusal(for: set) {
            flushDrafts()
            logRefusal = reason
            return
        }

        if let reps = parsedReps, reps > 0 {
            let loadToStore: Double = {
                if let load = parsedLoad {
                    return load
                }
                if let actual = set.actualLoad {
                    return actual
                }
                return set.plannedLoad
            }()

            // Flexible: the first set moves this session to today, and the ones after it with it. Before the set is stored.
            BlockReschedule.followFirstSet(of: session, context: context, now: Self.clock())
            title = session.date.formatted(date: .abbreviated, time: .omitted)     // the screen is titled with the date

            // The session starts when its first working set is logged; stamped once, never overwritten. The same clock as `completedAt`.
            session.stampStartIfNeeded(Self.clock())

            // 1) Update UI state
            set.actualReps = reps
            set.actualLoad = loadToStore
            set.status = .completed
            set.editSnapshot = nil          // an edit in progress ends here: this IS the save
            set.draft = SetDraft()
            exercise.sets[setIdx] = set

            // 2) Sync fresh data into matching SessionItem before coaching
            if let matchingItem = Self.sessionItem(for: exercise, in: session) {
                let idx = setIndex - 1

                if idx >= 0 {
                    // In every mode an untouched RIR is stored as unset: the plan's number is never recorded as an actual.
                    let rirToStore = set.actualRIR ?? RIREntry.unset

                    // As the save writes them (`SessionItem.put`): no array grows for a blank.
                    SessionItem.put(reps, at: idx, in: &matchingItem.actualReps, blank: nil, filler: 0)
                    SessionItem.put(loadToStore, at: idx, in: &matchingItem.actualLoads, blank: nil, filler: 0)
                    if rirToStore != RIREntry.unset || idx < matchingItem.actualRIRs.count {
                        RIREntry.setRecorded(matchingItem, at: idx, to: rirToStore)
                    }
                    SessionItem.put(set.usedRestPause, at: idx, in: &matchingItem.usedRestPauseFlags, blank: false)
                    SessionItem.put(set.restPausePattern, at: idx, in: &matchingItem.restPausePatternsBySet, blank: "")
                    SessionItem.put(DropSetEntry.pattern(set.usedDropSet ? set.dropSets : [],
                                                         over: SessionItem.row(matchingItem.dropSetPatternsBySet, idx, ""), unit: loadUnit),
                                    at: idx, in: &matchingItem.dropSetPatternsBySet, blank: "")

                    exercise.coachMessage = Self.coachLine(for: matchingItem, in: session, context: context, history: coachHistory)

                }
            }

            if let note = exercise.shortItemNote { exercise.coachMessage = note }
            exercises[exerciseIdx] = exercise
            // onSetCompleted(exercise: exercise, set: set)
            persist(using: context)
            return
        }

        exercises[exerciseIdx] = exercise
        persist(using: context)
    }

    func updateActualLoad(exerciseID: UUID, setIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            let changed = set.actualLoadText != text     // a field writing back what it shows is not typing
            set.actualLoadText = text

            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                set.actualLoad = nil
            } else if let value = LoadInput.storedLb(from: trimmed, unit: loadUnit, currentStoredLb: set.actualLoad) {
                // nil = unreadable, or the text a stored load already displays as: no write (no drift).
                set.actualLoad = max(0, value)
            }
            if set.isOpen, changed { set.draft.loadText = text; set.draft.load = set.actualLoad }
        }
    }

    func updateActualReps(exerciseID: UUID, setIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            let changed = set.actualRepsText != text
            set.actualRepsText = text

            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                set.actualReps = nil
            } else if let value = Int(trimmed) {
                set.actualReps = value
            }
            if set.isOpen, changed { set.draft.repsText = text; set.draft.reps = set.actualReps }
        }
    }

    func updateActualRIR(exerciseID: UUID, setIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                set.actualRIR = nil
            } else if let value = Int(trimmed) {
                set.actualRIR = value
            }
            if set.isOpen { set.draft.rir = set.actualRIR }
        }
    }

    func updateRestPauseToggle(exerciseID: UUID, setIndex: Int, isOn: Bool) {
        editInput(exerciseID, setIndex) { set in
            set.usedRestPause = isOn
            if !isOn { set.restPausePattern = "" }
            if set.isOpen { set.draft.restPause = isOn ? true : nil; if !isOn { set.draft.restPausePattern = nil } }
        }
    }

    func updateRestPausePattern(exerciseID: UUID, setIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            set.restPausePattern = text
            if set.isOpen { set.draft.restPausePattern = text.isEmpty ? nil : text }
        }
    }

    private static func draftDrops(_ set: UISessionSet) -> [SetDraft.Drop]? {
        set.dropSets.isEmpty ? nil : set.dropSets.map { .init(load: $0.loadText, reps: $0.repsText) }
    }

    func updateDropSetToggle(exerciseID: UUID, setIndex: Int, isOn: Bool) {
        editInput(exerciseID, setIndex) { set in
            set.usedDropSet = isOn
            if isOn && set.dropSets.isEmpty {
                set.dropSets = [DropSetEntry()]
            } else if !isOn {
                set.dropSets = []
            }
            if set.isOpen { set.draft.dropSet = isOn ? true : nil; set.draft.drops = Self.draftDrops(set) }
        }
    }

    func updateDropSetLoad(exerciseID: UUID, setIndex: Int, dropIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            guard dropIndex < set.dropSets.count, set.dropSets[dropIndex].loadText != text else { return }
            set.dropSets[dropIndex].loadText = text
            if set.isOpen { set.draft.drops = Self.draftDrops(set) }
        }
    }

    func updateDropSetReps(exerciseID: UUID, setIndex: Int, dropIndex: Int, text: String) {
        editInput(exerciseID, setIndex) { set in
            guard dropIndex < set.dropSets.count, set.dropSets[dropIndex].repsText != text else { return }
            set.dropSets[dropIndex].repsText = text
            if set.isOpen { set.draft.drops = Self.draftDrops(set) }
        }
    }

    func addDropSet(exerciseID: UUID, setIndex: Int) {
        editInput(exerciseID, setIndex) { set in
            guard set.dropSets.count < 3 else { return }
            set.dropSets.append(DropSetEntry())
            if set.isOpen { set.draft.drops = Self.draftDrops(set) }
        }
    }
    
    func skipSet(exerciseID: UUID, setIndex: Int, reason: SetFeedback = .none, context: ModelContext) {
            guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
            guard let setIdx = exercises[exerciseIdx].sets.firstIndex(where: { $0.index == setIndex }) else { return }

            let status: SetStatus = {
                switch reason {
                case .pain: return .skippedPain
                case .soreness: return .skippedSoreness
                case .disruption: return .skippedDisruption
                case .fatigue: return .skippedFatigue
                case .none: return .skipped
                }
            }()

        exercises[exerciseIdx].sets[setIdx].status = status
        exercises[exerciseIdx].sets[setIdx].draft = SetDraft()
        exercises[exerciseIdx].sets[setIdx].actualLoad = nil
        exercises[exerciseIdx].sets[setIdx].actualReps = nil
        exercises[exerciseIdx].sets[setIdx].actualRIR = nil
        exercises[exerciseIdx].sets[setIdx].usedRestPause = false
        exercises[exerciseIdx].sets[setIdx].restPausePattern = ""
        exercises[exerciseIdx].sets[setIdx].usedDropSet = false
        exercises[exerciseIdx].sets[setIdx].dropSets = []
        exercises[exerciseIdx].sets[setIdx].actualLoadText = exercises[exerciseIdx].sets[setIdx].requiresLoadEntry && exercises[exerciseIdx].sets[setIdx].plannedLoad <= 0 ? "" : "0"
        exercises[exerciseIdx].sets[setIdx].actualRepsText = "\(exercises[exerciseIdx].sets[setIdx].plannedReps)"
        if let note = exercises[exerciseIdx].shortItemNote { exercises[exerciseIdx].coachMessage = note }

        persist(using: context)
    }
    
    /// A note still being typed (the field has the cursor), by exercise row. Not published: a keystroke redraws nothing.
    private var typedNotes: [UUID: String] = [:]

    /// Stored with the set drafts: after the same pause in typing, and on every action and exit that stores them.
    func noteTyped(exerciseID: UUID, text: String) {
        // A field filling itself with the stored note is not typing.
        guard typedNotes[exerciseID] != nil || exercises.contains(where: { $0.id == exerciseID && $0.sessionNote != text }) else { return }
        typedNotes[exerciseID] = text
        saveAfterThePause()
    }

    /// A note as the store holds it: trimmed, and nothing when blank.
    private static func storedNote(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The app is leaving the foreground: a note still being typed is stored, as if the field had been left.
    func commitTypedNotes(context: ModelContext) {
        for (exerciseID, text) in typedNotes {
            guard let exercise = exercises.first(where: { $0.id == exerciseID }), exercise.sessionNote != text else { continue }
            setSessionNote(exerciseID: exerciseID, text: text, context: context)
        }
        typedNotes = [:]
    }

    /// The exercise's note for this session: kept on the row and saved with the rest of the item.
    func setSessionNote(exerciseID: UUID, text: String, context: ModelContext) {
        typedNotes[exerciseID] = nil
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
        exercises[exerciseIdx].sessionNote = text
        persist(using: context)
    }

    func setPumpRating(exerciseID: UUID, setIndex: Int, rating: PumpRating, context: ModelContext) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
        guard let setIdx = exercises[exerciseIdx].sets.firstIndex(where: { $0.index == setIndex }) else { return }
        exercises[exerciseIdx].sets[setIdx].pumpRating = rating
        persist(using: context)
    }

    /// "Edit set" on a logged or skipped set: unlocks the inputs and changes NOTHING. The values as logged stay in the fields
    /// (load, reps, RIR, rest-pause, drops) until the user changes them; the set keeps its status and persisted data until
    /// Save (the normal log path), and Cancel puts every field back exactly as logged. A snapshot held in the row, not in the
    /// store, is what makes cancel exact; `persist` writes the snapshot while an edit is open, so no other save can leak it.
    func editSet(exerciseID: UUID, setIndex: Int, context: ModelContext) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
        guard let setIdx = exercises[exerciseIdx].sets.firstIndex(where: { $0.index == setIndex }) else { return }
        exercises[exerciseIdx].sets[setIdx].beginEdit()
    }

    func cancelEditSet(exerciseID: UUID, setIndex: Int) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
        guard let setIdx = exercises[exerciseIdx].sets.firstIndex(where: { $0.index == setIndex }) else { return }
        exercises[exerciseIdx].sets[setIdx].cancelEdit()
    }

    /// Save = log again: the same path as the Log button, so the plan memory, coaching and persistence stay one code path.
    func saveEditedSet(exerciseID: UUID, setIndex: Int, context: ModelContext) {
        handleSetLogged(exerciseID: exerciseID, setIndex: setIndex, context: context)
    }

    private func onSetCompleted(exercise: UISessionExercise, set: UISessionSet) {
        // Hook for timers / haptics later if we want.
    }

    func addSet(toExerciseID exerciseID: UUID, context: ModelContext) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }

        flushDrafts()
        var exercise = exercises[exerciseIdx]
        guard exercise.targetSets < 6 else { return }

        let seedSet = exercise.sets
            .filter { $0.index <= exercise.targetSets }
            .last ?? exercise.sets.last

        // The new row is the next planned row, so it is the one the card shows: every row past the planned ones (the spare row
        // kept off screen, a top set) moves down one and keeps its role and its logged data.
        let nextIndex = exercise.targetSets + 1
        for i in exercise.sets.indices where exercise.sets[i].index > exercise.targetSets {
            exercise.sets[i].index += 1
        }

        let plannedLoad = seedSet?.plannedLoad ?? 0
        let plannedReps = seedSet?.plannedReps ?? 10
        let plannedRIR = seedSet?.plannedRIR ?? 2

        let bodyweight = Self.isBodyweight(exercise.exerciseId, in: session)
        let newSet = UISessionSet(
            index: nextIndex,
            exerciseId: exercise.exerciseId,
            plannedLoad: plannedLoad,
            plannedReps: plannedReps,
            plannedRIR: plannedRIR,
            actualLoad: nil,
            actualReps: nil,
            actualRIR: nil,
            status: .notStarted,
            usedRestPause: false,
            restPausePattern: "",
            unit: loadUnit,
            // As on a normal open: it takes the lift's load, or a weighted lift waits for one.
            emptyLoadWhenUnplanned: !bodyweight,
            isBodyweight: bodyweight
        )

        exercise.targetSets += 1
        exercise.setCountChanged = true
        exercise.sets.append(newSet)
        exercise.sets.sort { $0.index < $1.index }

        let parts = exercise.detail.components(separatedBy: " · ")
        let weekText = parts.indices.contains(0) ? parts[0] : "Week \(exercise.weekIndex)"
        let muscleText = parts.indices.contains(1) ? parts[1] : nil
        let repsText = "\(plannedReps) reps"
        let rirText = EffortTracking.aimText(plannedRIR)
        let setsText = "\(exercise.targetSets) sets"

        exercise.detail = EffortTracking.joined([weekText, muscleText, setsText, repsText, rirText])

        exercises[exerciseIdx] = exercise
        // A save keeps what is stored by position, so the stored rows move down with the screen's.
        Self.sessionItem(for: exercise, in: session)?.insertBlankRow(at: nextIndex - 1)
        persist(using: context)
        exercises[exerciseIdx].setCountChanged = false
        // The count changed: a line that counts the sets is rebuilt from the saved item.
        if let item = Self.sessionItem(for: exercise, in: session) {
            Self.recountNote(of: item, in: session, context: context)
            exercises[exerciseIdx].coachMessage = item.coachNote ?? ""
            persist(using: context)
        }
    }
    
    // MARK: - Swap Logic

    /// The coach's line for one exercise as its item stands: what logging a set shows, and what a change of its set count recomputes.
    static func coachLine(for matchingItem: SessionItem, in session: Session, context: ModelContext, history: CoachHistory? = nil) -> String {
        // Size the bump with the SAME inputs the write-back path
        // (PlanMemoryEngine) uses, so the "increase earned → X" message
        // equals the value written to the next session's plan. Previously
        // this call omitted minLoadIncrement (falling to a base-scaled +5)
        // and the project() data, while the write-back passed the profile's
        // step (e.g. 2.5) + e1rm floor — two paths, two numbers.
        let history = history ?? CoachHistory()
        let allSessionsForRec = history.sessions(in: context)
        let recProfile = try? context.fetch(FetchDescriptor<UserProfile>()).first
        let recUnit = recProfile?.loadUnit ?? .lb
        let recLoadIncrement = UserProfile.loadStep(for: matchingItem.exerciseId, profile: recProfile, unit: recUnit)
        let recCustomExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        // The lifter-level "ratings not informative" mark, the same one the write-back reads, so the line and the plan agree.
        let recRatingsUninformative = history.ratingsUninformative(asOf: session, allSessions: allSessionsForRec)
        let cleanCount = history.cleanCount(for: matchingItem, in: session, allSessions: allSessionsForRec,
                                            now: Self.clock(), ratingsUninformative: recRatingsUninformative)
        // Project the SAME next session the write-back writes to, so the
        // message's peak/lastKnownLoad come from the TARGET wave —
        // identical to PlanMemoryEngine's write. Falls back to the current
        // item when no future session is materialized (the write-back
        // no-ops then too, so there is nothing to disagree with).
        let recResolvedTarget = PlanMemoryEngine.writableTarget(
            for: matchingItem,
            after: session,
            in: allSessionsForRec
        )
        let recTargetItem = recResolvedTarget ?? matchingItem
        // Tell CoachingEngine whether a target actually exists, so the
        // message can name the week the load lands in — and say nothing
        // numeric when this is the last session of its wave in the block.
        // An edited, already-planned target is never written (propagate path), so
        // the message says its plan stays as set instead of promising a number. An
        // EMPTY target is seeded regardless of planEdited, so it still reads .exists.
        let recCarryForwardTarget: CoachingEngine.CarryForwardTarget = {
            guard let target = recResolvedTarget else {
                if PlanMemoryEngine.nextTargetItem(for: matchingItem, after: session, in: allSessionsForRec, includingStarted: true) != nil {
                    return .nextStarted
                }
                return session.isAddedByLifter ? .endOfAddedSession : .endOfChain
            }
            let hasPlan = target.suggestedLoad != 0 || target.plannedLoadsBySet.contains { $0 != 0 }
            return target.planEdited && hasPlan ? .existsEdited : .exists
        }()
        let recProjection = LoadProjectionService.project(
            exerciseId: recTargetItem.exerciseId,
            targetReps: recTargetItem.targetReps,
            targetRIR: recTargetItem.targetRIR,
            repMin: recTargetItem.repMin ?? recTargetItem.targetReps,
            repMax: recTargetItem.repMax ?? recTargetItem.targetReps,
            currentWaveRaw: recTargetItem.waveRaw,
            allSessions: history.past(recTargetItem.exerciseId, for: session, allSessions: allSessionsForRec, now: Self.clock()),
            activeMesoSessionIDs: LoadProjectionService.activeMesoSessionIDs(from: context, now: Self.clock()),
            loadIncrement: recLoadIncrement,
            unit: recUnit,
            referenceDate: Self.clock(),
            bodyWeight: recProfile?.bodyWeight,
            customExercises: recCustomExercises,
            ratingsUninformative: recRatingsUninformative
        )
        if !session.countsAsPerformance {
            return ReducedSession.coachLine
        } else if let recommendation = CoachingEngine.recommend(
            for: matchingItem,
            minLoadIncrement: recLoadIncrement,
            unit: recUnit,
            mesoPhase: session.mesoPhase,
            consecutiveCleanCount: cleanCount,
            peakE1RM: recProjection?.peakE1RM,
            lastKnownLoad: recProjection?.lastLoad,
            carryForwardTarget: recCarryForwardTarget,
            priorExposureWasRIRHold: CoachingEngine.priorExposureWasRIRHold(for: matchingItem, in: session, allSessions: allSessionsForRec),
            ratingsUninformative: recRatingsUninformative,
            isProgressionExempt: UserProfile.isProgressionExempt(
                exerciseId: matchingItem.exerciseId,
                profile: recProfile
            ),
            loadCap: CoachingEngine.LoadCap.resolve(
                for: matchingItem, in: session, allSessions: allSessionsForRec,
                profile: recProfile, customExercises: recCustomExercises
            ),
            landing: recResolvedTarget.flatMap {
                PlanMemoryEngine.landing(for: matchingItem, in: session, target: $0, allSessions: allSessionsForRec)
            },
            loadBase: UserProfile.loadBase(for: matchingItem.exerciseId, profile: recProfile)
        ) {
            return recommendation.message
        } else {
            // No load coach line (a bodyweight lift has no load): its line is about reps.
            return BodyweightCoachLine.message(
                for: matchingItem, in: session, allSessions: allSessionsForRec, customExercises: recCustomExercises) ?? ""
        }
    }

    /// A line that counts the logged sets against the planned ones ("Back-offs: 2 of 3 logged.", "3 sets in. Finish the session."):
    /// it goes out of date when the set count changes.
    static func countsLoggedSets(_ note: String) -> Bool {
        !note.hasPrefix("ℹ️") && note.range(of: #"\d+ of \d+ (planned sets )?logged\.|\d+ sets in\. Finish the session\."#, options: .regularExpression) != nil
    }

    /// After a set-count change: a line that counts the sets is rebuilt from the item as it now stands. Any other line is left.
    static func recountNote(of item: SessionItem, in session: Session, context: ModelContext) {
        guard session.status != .completed, let note = item.coachNote, countsLoggedSets(note) else { return }
        let line = coachLine(for: item, in: session, context: context)
        item.coachNote = line.isEmpty ? nil : line
    }

    /// The SwiftData item behind a UI row, by identity. Nil when the row has no item yet.
    static func sessionItem(for exercise: UISessionExercise, in session: Session) -> SessionItem? {
        guard let itemID = exercise.itemID else { return nil }
        return session.items.first { $0.id == itemID }
    }

    /// What to ask before swapping the exercise at `index`; nil when it has no logged set to lose.
    func swapQuestion(at index: Int) -> String? {
        guard exercises.indices.contains(index) else { return nil }
        let logged = exercises[index].sets.filter(\.isLogged).count
        return logged == 0 ? nil : SwapConfirmText.message(logged: logged, name: exercises[index].name)
    }

    /// Items a swap has just sized, until the save that writes their load.
    private var sizedByASwap: [PersistentIdentifier: Date] = [:]

    func swapExercise(at index: Int, with catalogExercise: CatalogExercise, context: ModelContext) {
        guard exercises.indices.contains(index) else { return }
        
        var exercise = exercises[index]
        exercise.exerciseId = catalogExercise.id
        exercise.name = catalogExercise.name

        // Reset loads, text fields, and logged data when we swap to a new exercise.
        let toBodyweight = Self.isBodyweight(catalogExercise.id, in: session)
        for i in exercise.sets.indices {
            // numeric values
            exercise.sets[i].plannedLoad = 0.0
            exercise.sets[i].actualLoad = nil
            exercise.sets[i].actualReps = nil
            exercise.sets[i].actualRIR = nil
            exercise.sets[i].status = .notStarted
            exercise.sets[i].draft = SetDraft()
            exercise.sets[i].usedRestPause = false
            exercise.sets[i].restPausePattern = ""
            exercise.sets[i].usedDropSet = false
            exercise.sets[i].dropSets = []

            // Recomputed for the new lift, by the rule a normal open uses: a planned or top set of a weighted lift waits for a load.
            exercise.sets[i].requiresLoadEntry = !toBodyweight && (exercise.sets[i].index <= exercise.targetSets || exercise.sets[i].isTop)

            // text fields shown in the UI
            exercise.sets[i].plannedLoadText = "0"
            exercise.sets[i].actualLoadText = exercise.sets[i].requiresLoadEntry && exercise.sets[i].plannedLoad <= 0 ? "" : "0"
            exercise.sets[i].plannedRepsText = "\(exercise.sets[i].plannedReps)"
            exercise.sets[i].actualRepsText = "\(exercise.sets[i].plannedReps)"
        }


        exercise.detail = "Week \(exercise.weekIndex) · \(catalogExercise.primaryMuscle.rawValue.capitalized) · \(exercise.prescriptionDetailLine.replacingOccurrences(of: "Week \(exercise.weekIndex) · ", with: ""))"
        exercise.coachMessage = ""
        exercise.prescriptionNotes = nil
        exercise.intensifierNotes = nil

        var sizedAt: Date?
        var sized: SizedRecord?
        // The new lift's loads (`ReLift`): the slot's reps, RIR, roles and bands stay. A row with nothing to size it stays empty.
        // persist() writes them to the item's planned arrays, and the base follows the rows (`syncBase`).
        if let item = Self.sessionItem(for: exercise, in: session) {
            let loads = ReLift.loads(to: catalogExercise.id, for: item, in: session, context: context, now: Self.clock())
            if loads.backOff != nil { sizedAt = Self.clock() }
            sized = SizedRecord(exerciseId: catalogExercise.id, backOff: loads.backOffFrom, top: loads.topFrom)
            for i in exercise.sets.indices {
                let load = loads.load(isTop: exercise.sets[i].isTop)
                guard load > 0 else { continue }
                exercise.sets[i].plannedLoad = load
                exercise.sets[i].plannedLoadText = formatLoad(load)
                // A planned working set shows the load in its Load field, as a normal open does (UISessionSet.init); without this
                // the field stays empty while Log would save the planned load. Extra rows keep their "0".
                if exercise.sets[i].requiresLoadEntry {
                    exercise.sets[i].actualLoadText = LoadFormatter(unit: loadUnit).oneDecimal(load)
                }
            }
        }

        exercises[index] = exercise

        // Write back to the swapped item by identity — never by exerciseId, which can match another
        // item of the same exercise earlier in the session.
        if let item = Self.sessionItem(for: exercise, in: session) {
            let fingerprint = item.writeFingerprint()
            defer { item.stampIfChanged(since: fingerprint) }
            item.recordSwap(to: catalogExercise.id)
            item.exerciseId = catalogExercise.id
            item.exerciseNameSnapshot = catalogExercise.name
            item.prescriptionNotes = nil
            item.intensifierNotes = nil
            item.setDrafts = nil
            item.planEdited = false      // the edits were to the old lift's plan
            item.loadSizedAt = nil       // the old lift's; persist() records the new one once the load is written
            // The old lift's loads, base and rows: a save keeps what it finds, so none of them may stay on the new lift.
            item.suggestedLoad = 0
            item.plannedLoadsBySet = Array(repeating: 0, count: item.plannedLoadsBySet.count)
            item.clearLoggedRows()
            item.sizedRecord = sized      // the new lift's; the old lift's goes with its loads
            sizedByASwap[item.persistentModelID] = sizedAt
        }
    }

    func addExercise(_ catalogExercise: CatalogExercise, context: ModelContext) {
        // If the user already "completed" the session, adding an exercise means we're back in progress.
        if session.status == .completed {
            session.status = .inProgress
            session.completedAt = nil
        }

        let newItem = SessionItemEditService.addExercise(catalogExercise, to: session, context: context, entry: "Today")

        do {
            try context.save()
        } catch {
            print("⚠️ Failed to add exercise: \(error)")
        }

        // On screen at once (no backing out), built as the next open will build it.
        let customExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        exercises.append(Self.makeExercise(newItem, in: session, unit: loadUnit, customExercises: customExercises))
    }
    
    /// False on a wave-based block, where `propagateAddedExerciseForward` would do nothing.
    var addedExerciseCanPropagate: Bool { !WavePrescriptionGuard.isWaveBasedBlock(session) }

    func propagateAddedExerciseForward(exerciseId: String, context: ModelContext) {
        // The new item below is built from the source item's prescription, wave
        // included. On a wave-based block that injects this week's wave into every
        // other week of the day type, so the added exercise stays here only.
        guard !WavePrescriptionGuard.isWaveBasedBlock(session) else {
            print("⛔️ propagateAddedExerciseForward skipped: wave-based block.")
            return
        }

        guard let sourceItem = session.items.sorted(by: { $0.order < $1.order }).last(where: { $0.exerciseId == exerciseId }) else {
            return
        }

        let calendar = Calendar.current
        let sourceDate = calendar.startOfDay(for: session.date)
        let sourceOrder = sourceItem.order
        // Day-type identity, not calendar weekday — a session's weekday can shift
        // (e.g. the "Rest today" push) without its day type changing, and weekday
        // is not a reliable stand-in for day type once that happens.
        let sourceDayLabel = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !sourceDayLabel.isEmpty else {
            print("⚠️ propagateAddedExerciseForward: source session has no dayLabel to match on.")
            return
        }

        let descriptor = FetchDescriptor<Session>(
            sortBy: [SortDescriptor(\.date, order: .forward)]
        )

        do {
            let allSessions = try context.fetch(descriptor)

            let targets = allSessions.filter { other in
                guard other.id != session.id else { return false }
                guard other.status == .planned else { return false }
                // Followed in program order, a program session's place decides; a started, skipped or added one goes by its date.
                if ProgramOrder.applies(to: session), ProgramOrder.applies(to: other), BlockReschedule.isUnstarted(other) {
                    guard ProgramOrder.precedes(session, other) else { return false }
                } else {
                    guard calendar.startOfDay(for: other.date) > sourceDate else { return false }
                }
                guard other.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines) == sourceDayLabel else { return false }

                if let lhs = session.meso?.persistentModelID, let rhs = other.meso?.persistentModelID {
                    return lhs == rhs
                }

                return session.meso == nil && other.meso == nil
            }

            let customExercises = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
            for target in targets {
                let alreadyExists = target.items.contains { $0.exerciseId == exerciseId }
                if alreadyExists { continue }

                // A deload week gets the lift as a deload item (its own sets, reps and RIR), never the working prescription.
                if ProgramPlanPropagationService.isDeloadSession(target) {
                    guard let deloadItem = ProgramPlanPropagationService.deloadItem(for: sourceItem, in: target) else { continue }
                    for item in target.items where item.order >= sourceOrder { item.order += 1 }
                    context.insert(deloadItem)
                    target.items.append(deloadItem)
                    continue
                }

                let newItem = SessionItem(order: sourceOrder, exerciseId: sourceItem.exerciseId, exerciseNameSnapshot: sourceItem.exerciseNameSnapshot,
                                          targetReps: sourceItem.targetReps, targetSets: sourceItem.effectivePrescribedSets,
                                          targetRIR: sourceItem.targetRIR, suggestedLoad: sourceItem.suggestedLoad)
                // Planned rows up to the prescribed count, with their RIRs, roles and top spec: no spare rows.
                newItem.takePlan(from: sourceItem, bodyweight: ExerciseCatalog.isBodyweight(exerciseId: sourceItem.exerciseId, customExercises: customExercises))
                let rowCount = newItem.plannedRepsBySet.count
                newItem.actualReps = Array(repeating: 0, count: rowCount)
                newItem.actualLoads = Array(repeating: 0.0, count: rowCount)
                newItem.actualRIRs = RIREntry.unsetArray(count: rowCount)
                newItem.usedRestPauseFlags = Array(repeating: false, count: rowCount)
                newItem.restPausePatternsBySet = Array(repeating: "", count: rowCount)

                for item in target.items where item.order >= sourceOrder {
                    item.order += 1
                }

                target.items.append(newItem)
            }

            try context.save()
        } catch {
            print("⚠️ Failed to propagate added exercise forward: \(error)")
        }
    }
    
    // MARK: - Drafts (typed, not logged)

    /// The item's drafts are exactly those of its unlogged rows.
    private func storeDrafts(of exercise: UISessionExercise, on item: SessionItem) {
        var drafts: [Int: SetDraft] = [:]
        for set in exercise.sets where set.isOpen && !set.draft.isEmpty { drafts[set.index] = set.draft }
        let data = SetDraft.encode(drafts)
        if item.setDrafts != data { item.setDrafts = data }
    }

    /// How long typing has to pause before the drafts are stored.
    static var draftPause: TimeInterval = 0.7     // a test lengthens it, so only an action can store what was typed

    /// Rows typed into since the last save, by exercise row, and the pause being waited out.
    private var unsavedDrafts: Set<UUID> = []
    private var draftSave: DispatchWorkItem?

    /// Stores what has been typed, now: the pause has passed, the field was left, or the screen is being left.
    func flushDrafts() {
        draftSave?.cancel()
        draftSave = nil
        let pending = unsavedDrafts
        unsavedDrafts = []
        guard !pending.isEmpty || !typedNotes.isEmpty, session.isLive, let context = session.modelContext else { return }
        for exercise in exercises {
            guard pending.contains(exercise.id) || typedNotes[exercise.id] != nil,
                  let item = Self.sessionItem(for: exercise, in: session) else { continue }
            if pending.contains(exercise.id) { storeDrafts(of: exercise, on: item) }
            // Written to the row only: publishing it would redraw the screen in the middle of typing.
            if let text = typedNotes[exercise.id], item.sessionNote != Self.storedNote(text) {
                item.sessionNote = Self.storedNote(text)
            }
        }
        guard context.hasChanges else { return }
        // Only this screen reads a draft: a save of drafts alone changes nothing another screen shows. A note is read elsewhere, but
        // other screens need not hear of it mid-typing: the save made when its field is left tells them.
        let draftsAlone = context.insertedModelsArray.isEmpty && context.deletedModelsArray.isEmpty
            && context.changedModelsArray.allSatisfy { $0 is SessionItem }
        do {
            try coachHistory.ownSave { if draftsAlone { try DataChanges.shared.quietly { try context.save() } } else { try context.save() } }
        } catch {
            print("⚠️ Failed to save drafts: \(error)")
        }
    }

    /// The app is leaving the foreground: everything typed is stored, as if the fields had been left.
    func leaveForeground(context: ModelContext) {
        flushDrafts()
        commitTypedNotes(context: context)
    }

    /// One edit of an input or switch. On an unlogged set it is noted as a draft and stored after a pause in typing, so it survives a
    /// restart; nothing else in the store changes.
    private func editInput(_ exerciseID: UUID, _ setIndex: Int, _ edit: (inout UISessionSet) -> Void) {
        guard let exerciseIdx = exercises.firstIndex(where: { $0.id == exerciseID }),
              let setIdx = exercises[exerciseIdx].sets.firstIndex(where: { $0.index == setIndex }) else { return }
        var set = exercises[exerciseIdx].sets[setIdx]
        edit(&set)
        if set.isOpen && !set.draft.isEmpty { set.draft.unit = loadUnit.rawValue }
        exercises[exerciseIdx].sets[setIdx] = set
        guard set.isOpen, Self.sessionItem(for: exercises[exerciseIdx], in: session) != nil else { return }
        unsavedDrafts.insert(exerciseID)
        saveAfterThePause()
    }

    private func saveAfterThePause() {
        draftSave?.cancel()
        let save = DispatchWorkItem { [self] in flushDrafts() }
        draftSave = save
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.draftPause, execute: save)
    }

    // MARK: - Persist UI → SwiftData

    /// Push current UI state into the underlying `Session` / `SessionItem`s.
    func persist(using context: ModelContext) {
        // This save stores every row's drafts.
        draftSave?.cancel(); draftSave = nil; unsavedDrafts = []
        for uiExercise in exercises {
            guard let item = Self.sessionItem(for: uiExercise, in: session) else { continue }

            let fingerprint = item.writeFingerprint()
            // Declared first so it runs after the stamp, which would clear it: the swap's own write is what the date records.
            defer { if let at = sizedByASwap[item.persistentModelID] { item.loadSizedAt = at; sizedByASwap[item.persistentModelID] = nil } }
            defer { item.stampIfChanged(since: fingerprint) }

            // Sync basic exercise info (including swaps)
            item.exerciseId = uiExercise.exerciseId
            item.exerciseNameSnapshot = uiExercise.name
            // Written only when this screen changed it (Add Set): a save never restates the set count it opened with.
            if uiExercise.setCountChanged { item.targetSets = uiExercise.targetSets }

            let setCount = uiExercise.sets.count

            // A save writes what the screen owns and keeps everything else as stored: a row's plan when the row is planned, its
            // actuals when it is logged (or was, and is skipped now). No array is shortened, and none grows for a blank
            // (`SessionItem.put`): the optional extra row writes nothing until it holds something.
            if uiExercise.sets.contains(where: \.isTop) {
                var roles = item.setRolesBySet ?? []
                for k in 0..<min(setCount, roles.count) { roles[k] = "" }
                for uiSet in uiExercise.sets where uiSet.isTop && uiSet.index - 1 < setCount {
                    SessionItem.put(SessionItem.topRole, at: uiSet.index - 1, in: &roles, blank: "")
                }
                item.setRolesBySet = roles
            }

            // A finished session is a record: a planned row it left empty stays empty, never filled with the base the screen shows in
            // its place. A swap is the exception: it sizes the new lift's plan.
            let fillsEmptyPlans = session.status != .completed || sizedByASwap[item.persistentModelID] != nil

            for liveSet in uiExercise.sets {
                let uiSet = liveSet.persistedView          // an open edit is not persisted until Save
                let idx = uiSet.index - 1
                guard idx >= 0 && idx < setCount else { continue }

                // Planned: only the rows the plan has (the planned sets and the top rows). The logger's extra row past targetSets is shown with
                // the base reps / RIR, but that is not a prescription: it stays at the array padding (0) in the store.
                if idx < item.targetSets || uiSet.isTop {
                    if fillsEmptyPlans || SessionItem.row(item.plannedRepsBySet, idx, 0) != 0 {
                        SessionItem.put(uiSet.plannedReps, at: idx, in: &item.plannedRepsBySet, blank: 0)
                    }
                    if fillsEmptyPlans || SessionItem.row(item.plannedLoadsBySet, idx, 0) != 0 {
                        SessionItem.put(uiSet.plannedLoad, at: idx, in: &item.plannedLoadsBySet, blank: 0)
                    }
                    if fillsEmptyPlans || SessionItem.row(item.plannedRIRsBySet, idx, 0) != 0 {
                        SessionItem.put(uiSet.plannedRIR ?? item.targetRIR, at: idx, in: &item.plannedRIRsBySet, blank: 0)
                    }
                }

                // Actuals and switches are written for a LOGGED set alone. A set that is only typed into is a draft (`storeDrafts`),
                // so no save (this one runs for the whole screen) can turn it into work done.
                if uiSet.isLogged {
                    let reps = max(0, uiSet.actualReps ?? 0)
                    // A logged set keeps its reps and load together. Persist load even if 0 when reps exist (BW/no-load work).
                    SessionItem.put(reps, at: idx, in: &item.actualReps, blank: reps > 0 ? nil : 0, filler: 0)
                    SessionItem.put(reps > 0 ? uiSet.actualLoad ?? 0 : 0, at: idx, in: &item.actualLoads, blank: reps > 0 ? nil : 0, filler: 0)
                    let rir = max(RIREntry.unset, uiSet.actualRIR ?? RIREntry.unset)
                    if rir != RIREntry.unset || idx < item.actualRIRs.count { RIREntry.setRecorded(item, at: idx, to: rir) }
                    SessionItem.put(uiSet.usedRestPause, at: idx, in: &item.usedRestPauseFlags, blank: false)
                    if SessionItem.row(item.restPausePatternsBySet, idx, "") == "SKIP" {     // the skip's reason went with it
                        SessionItem.put("", at: idx, in: &item.setFeedbackBySet, blank: "")
                    }
                    SessionItem.put(uiSet.restPausePattern, at: idx, in: &item.restPausePatternsBySet, blank: "")
                    SessionItem.put(uiSet.pumpRating.rawValue, at: idx, in: &item.pumpRatingsBySet, blank: 0)
                    // Drop set tracking
                    SessionItem.put(DropSetEntry.pattern(uiSet.usedDropSet ? uiSet.dropSets : [],
                                                         over: SessionItem.row(item.dropSetPatternsBySet, idx, ""), unit: loadUnit),
                                    at: idx, in: &item.dropSetPatternsBySet, blank: "")
                } else if uiSet.status.isAnySkip {
                    item.reachRow(idx)                                   // a skipped set has its row in every array
                    if item.actualReps[idx] > 0 {                        // a logged set, skipped now: the work goes with it
                        item.actualReps[idx] = 0
                        item.actualLoads[idx] = 0
                        RIREntry.setRecorded(item, at: idx, to: RIREntry.unset)
                        item.pumpRatingsBySet[idx] = 0
                    }
                    item.usedRestPauseFlags[idx] = false
                    item.dropSetPatternsBySet[idx] = ""
                    item.restPausePatternsBySet[idx] = "SKIP"
                    item.setFeedbackBySet[idx] = uiSet.status.feedbackValue.rawValue
                } else {
                    // An open set's switches live in its draft; what else the row stores is left alone.
                    SessionItem.put(false, at: idx, in: &item.usedRestPauseFlags, blank: false)
                    SessionItem.put("", at: idx, in: &item.restPausePatternsBySet, blank: "")
                    SessionItem.put("", at: idx, in: &item.dropSetPatternsBySet, blank: "")
                }
            }

            item.syncBase()

            item.isCompleted = uiExercise.isComplete
            item.coachNote = uiExercise.coachMessage.isEmpty ? nil : uiExercise.coachMessage
            // A note still being typed is newer than the row's copy.
            item.sessionNote = Self.storedNote(typedNotes[uiExercise.id] ?? uiExercise.sessionNote)
            storeDrafts(of: uiExercise, on: item)
        }

        // Update overall session status
        let anyLoggedSet = exercises
            .flatMap { $0.sets }
            .contains { $0.status == .completed }

        // A save never completes a session: only `finish` does. A finished session stays completed while every planned row is done
        // (a new unlogged set or exercise opens it again); an unfinished one is in progress, whatever has been logged.
        let everyRowDone = exercises.allSatisfy({ $0.isComplete })
        if everyRowDone && session.status == .completed {
            // stays completed
        } else if anyLoggedSet || (everyRowDone && !exercises.isEmpty) {
            session.status = .inProgress
        } else {
            session.status = .planned
        }

        // When the work ended: the moment the last planned row was logged or skipped, stamped once. `finish` keeps it, so the session's
        // date and length are those of the work, whenever Finish is tapped (or the launch pass finishes it).
        if everyRowDone, !exercises.isEmpty { stampWorkEnded() }

        // A finished session saved again (an edited set, a note): it is history. Carry-forward reads it, and never writes a baseline
        // into it or moves a set count for it again.
        if session.status == .completed {
            let planMemory = PlanMemoryEngine(context: context)
            planMemory.carryForwardPlans(from: session, adoptBaseline: false, regulateVolume: false, now: Self.clock())
            // Stale placeholder loads (incomplete or missing evidence in a chain): the same rule as the startup backfill.
            PlaceholderRefresh.afterCompletion(in: context)
            writeShortItemEndings(using: context)
        }

        do {
            try coachHistory.ownSave { try context.save() }
        } catch {
            print("⚠️ Failed to save session: \(error)")
        }
    }

    /// Ends the note of every lift that logged fewer sets than planned with what its next same-letter session now plans. Runs right after the
    /// carry-forward writes (Finish, and every later save of the finished session), on the screen's line and the saved note alike.
    /// Reduced: the plan is unchanged. No next session, or one with no load: no ending. A next session already started or done is history:
    /// the note is left as it is.
    private func writeShortItemEndings(using context: ModelContext) {
        guard exercises.contains(where: { $0.shortItemNote != nil }) else { return }
        let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        for i in exercises.indices {
            guard exercises[i].shortItemNote != nil,
                  let item = Self.sessionItem(for: exercises[i], in: session) else { continue }
            var ending: String?
            if !session.countsAsPerformance {
                ending = CoachingEngine.shortItemReducedEnding
            } else if let target = PlanMemoryEngine.writableTarget(for: item, after: session, in: all) {
                ending = CoachingEngine.shortItemEnding(source: item, target: target, unit: loadUnit)
            } else if PlanMemoryEngine.nextTargetItem(for: item, after: session, in: all, includingStarted: true) != nil {
                continue   // once the next one is started the note stays as it was: nothing more is written there
            }
            guard let note = exercises[i].shortItemNote(ending: ending) else { continue }
            exercises[i].coachMessage = note
            let fingerprint = item.writeFingerprint()
            item.coachNote = note
            item.stampIfChanged(since: fingerprint)
        }
    }

    private func currentExposure(
        for exercise: UISessionExercise,
        recentSet: UISessionSet
    ) -> ExerciseExposure? {
        let reps = recentSet.actualReps ?? recentSet.plannedReps
        let load = recentSet.actualLoad ?? recentSet.plannedLoad
        let rir = EffortTracking.mode == .off ? nil : (recentSet.actualRIR ?? recentSet.plannedRIR)

        guard reps > 0 else { return nil }

        return ExerciseExposure(
            date: session.date,
            waveRaw: exercise.waveRaw,
            repMin: exercise.repMin,
            repMax: exercise.repMax,
            rirMin: exercise.targetRIRMin,
            rirMax: exercise.targetRIRMax,
            load: load,
            reps: reps,
            rir: rir
        )
    }

    private func priorExposures(
        for exercise: UISessionExercise,
        context: ModelContext
    ) -> [ExerciseExposure] {
        let allSessions = (try? context.fetch(FetchDescriptor<Session>())) ?? []

        let sourceMesoID = session.meso?.persistentModelID

        func sameBlock(_ other: Session) -> Bool {
            switch (sourceMesoID, other.meso?.persistentModelID) {
            case let (lhs?, rhs?):
                return lhs == rhs
            case (nil, nil):
                return true
            default:
                return false
            }
        }

        var exposures: [ExerciseExposure] = []

        for other in allSessions {
            guard other.date < session.date else { continue }
            guard sameBlock(other) else { continue }

            guard let item = other.items.first(where: { $0.exerciseId == exercise.exerciseId }) else {
                continue
            }

            let workingSetCount = max(1, min(item.targetSets, max(
                item.actualReps.count,
                item.actualLoads.count,
                item.actualRIRs.count
            )))

            var best: ExerciseExposure?

            for idx in 0..<workingSetCount {
                let reps = (idx < item.actualReps.count) ? item.actualReps[idx] : 0
                guard reps > 0 else { continue }

                let load = (idx < item.actualLoads.count) ? item.actualLoads[idx] : 0
                let rir: Int? = RIREntry.recorded(item, at: idx)

                let exposure = ExerciseExposure(
                    date: other.date,
                    waveRaw: item.waveRaw,
                    repMin: item.repMin,
                    repMax: item.repMax,
                    rirMin: item.targetRIRMin,
                    rirMax: item.targetRIRMax,
                    load: load,
                    reps: reps,
                    rir: rir
                )

                if let existing = best {
                    if load > existing.load || (load == existing.load && reps > existing.reps) {
                        best = exposure
                    }
                } else {
                    best = exposure
                }
            }

            if let best {
                exposures.append(best)
            }
        }

        return exposures
    }


    private func formatLoad(_ value: Double) -> String {
        LoadFormatter(unit: loadUnit).zeroOrOneDecimal(value)
    }

    // MARK: - Recap + Persistence (History)

    func buildRecap(using context: ModelContext) -> SessionRecap {
        let profileDescriptor = FetchDescriptor<UserProfile>()
        let bodyWeight = try? context.fetch(profileDescriptor).first?.bodyWeight

        var exerciseSummaries: [SessionRecapExercise] = []
        exerciseSummaries.reserveCapacity(exercises.count)

        for exercise in exercises {
            let catalog = ExerciseCatalog.all.first(where: { $0.id == exercise.exerciseId })
            let primary = catalog?.primaryMuscle.rawValue.capitalized

            var setsCompleted = 0
            var totalRepsForExercise = 0
            var totalVolume: Double = 0
            var lastRIR: Int? = nil

            for set in exercise.sets where exercise.isPlannedRow(set) {
                guard set.status == .completed else { continue }

                let reps = set.actualReps ?? set.plannedReps
                let load = set.actualLoad ?? set.plannedLoad
                // RIR counts only when the lifter recorded it; the plan's number is never shown as an actual.
                let rir  = set.actualRIR   // logged RIR only
                let effLoad = E1RMCalculator.effectiveLoad(
                    actualLoad: load,
                    exerciseId: exercise.exerciseId,
                    bodyWeight: bodyWeight
                )

                setsCompleted += 1
                totalRepsForExercise += reps
                totalVolume += Double(reps) * effLoad

                // Track the last completed set's RIR
                if let rir = rir {
                    lastRIR = rir
                }
            }

            let matchingItem = Self.sessionItem(for: exercise, in: session)
            // The one e1RM definition (Domain/Analytics): best WORKING-set Epley at the effective load; warm-ups,
            // rest-pause, drop and skipped rows are not working sets. The items are already persisted with every set change.
            let topE1RM: Double? = matchingItem.flatMap { item in
                let best = AnalyticsEngine.ItemStats.of(item, bodyWeight: bodyWeight).bestE1RM
                return best > 0 ? best : nil
            }

            let summary = SessionRecapExercise(
                name: exercise.name,
                primaryMuscle: primary,
                sets: setsCompleted,
                reps: totalRepsForExercise,
                volume: totalVolume,
                lastSetRIR: lastRIR,
                topE1RM: topE1RM,
                sessionItem: matchingItem
            )

            guard setsCompleted > 0 else { continue }
            exerciseSummaries.append(summary)
        }

        return SessionRecap(
            date: session.date,
            weekIndex: session.weekIndex,
            title: title,
            subtitle: subtitle,
            exercises: exerciseSummaries,
            comparison: recapComparison(using: context)
        )
    }

    /// The "vs last time" section: one fetch, then the pure `SessionRecapComparison` (same source as the card's "Last A:" line).
    func recapComparison(using context: ModelContext) -> SessionRecapComparison? {
        let all = (try? context.fetch(FetchDescriptor<Session>())) ?? []
        let custom = (try? context.fetch(FetchDescriptor<CustomExercise>())) ?? []
        return SessionRecapComparison.make(for: session, allSessions: all, customExercises: custom, unit: loadUnit)
    }

    /// The recap's one-time effort note: only at the session where the lifter-level mark first holds (every compound rating in the last 2 sessions is 0).
    func lifterEffortNote(using context: ModelContext) -> String? {
        CoachingEngine.lifterNoteDue(asOf: session, allSessions: (try? context.fetch(FetchDescriptor<Session>())) ?? [], policy: .shipped)
    }

    /// Stamps when the work ended, once, and with it the session's date: now.
    ///
    /// A session begun on an earlier day keeps its own date: closing it later does not move the workout to that day. Its work ended
    /// when it was left, and nothing recorded when that was, so its start stands for it; still under way past midnight, it is now.
    private func stampWorkEnded(calendar: Calendar = .current) {
        guard session.completedAt == nil else { return }
        let now = Self.clock()
        let started = session.startedAt ?? session.date
        guard session.hasLoggedSet, session.date < calendar.startOfDay(for: now), started < calendar.startOfDay(for: now) else {
            session.completedAt = now
            session.date = now
            return
        }
        session.completedAt = now.timeIntervalSince(started) < Self.stillUnderWay ? now : started
    }

    private static let stillUnderWay: TimeInterval = 6 * 3600

    // MARK: Closing a session left unfinished

    /// The planned rows neither logged nor skipped.
    var openSetCount: Int {
        exercises.reduce(0) { sum, e in sum + e.sets.filter { e.isPlannedRow($0) && $0.status != .completed && !$0.status.isAnySkip }.count }
    }

    /// "Skip remaining sets and finish" is offered for a session left unfinished on an earlier day that still has open rows.
    var canSkipRemaining: Bool { openSetCount > 0 && session.isUnfinished(asOf: Self.clock()) }

    /// How many sessions "Use Y from now on" would change.
    func remainingSessions(for offer: RepeatedSwap, context: ModelContext) -> Int {
        guard let meso = session.meso else { return 0 }
        return offer.plan(in: meso, context: context, now: Self.clock()).targets.count
    }

    /// Every open planned row becomes a plain skip, with no reason: nothing about the next session's loads is held by it, and a
    /// reason already chosen on a row stays. Finish follows, as for any session.
    func skipRemainingSets(context: ModelContext) {
        for exercise in exercises {
            for set in exercise.sets where exercise.isPlannedRow(set) && set.status != .completed && !set.status.isAnySkip {
                skipSet(exerciseID: exercise.id, setIndex: set.index, reason: .none, context: context)
            }
        }
    }

    /// Every planned row was skipped and no set was logged, on a session that was never finished: Finish skips it instead of completing it
    /// (the screen asks first). A session finished before keeps its history: finishing it again updates that row, as it always did.
    func finishWouldSkip(using context: ModelContext) -> Bool {
        guard isSessionComplete, !exercises.isEmpty, session.status != .completed,
              !exercises.contains(where: { $0.sets.contains { $0.persistedView.status == .completed } }) else { return false }
        guard let id = session.id else { return true }
        let finishedBefore = (try? context.fetchCount(FetchDescriptor<SessionHistory>(predicate: #Predicate { $0.sessionId == id }))) ?? 0
        return finishedBefore == 0
    }

    /// Finish: the ONE place a session becomes completed. Called by the recap's Done (after the readiness answer, the Reduced toggle and the
    /// load-override reasons are final) and by the launch pass for a session left with every planned row done (`UnfinishedSessionAutoFinish`).
    /// Status, the carry-forward writes and the history row go to the store in the same save.
    /// `recap`: the one on screen; nil builds it here (the launch pass, which has no recap choices).
    func finish(using context: ModelContext, recap shownRecap: SessionRecap? = nil) throws {
        // Every planned row logged or skipped: the Complete button's own condition.
        guard isSessionComplete else { return }
        flushDrafts()          // stored before anything below clears drafts, so no later pause writes one back

        // Nothing logged: not a completed session. No status, history row, carry-forward, backup trigger or Health link; it is skipped.
        if finishWouldSkip(using: context) {
            try SessionItemEditService.skipUnlogged(session, now: Self.clock(), in: context)
            refreshFromSession()
            return
        }

        // 🔑 The history entry for this session, if it has one.
        // Match on sessionId when available (stable across date changes).
        // Fall back to date+week for legacy history entries that predate sessionId.
        let targetSessionId = session.id
        let dateBeforeFinish = session.date
        let targetWeek = session.weekIndex
        let descriptor = FetchDescriptor<SessionHistory>(
            predicate: #Predicate<SessionHistory> { history in
                history.sessionId == targetSessionId ||
                (history.sessionId == nil && history.date == dateBeforeFinish && history.weekIndex == targetWeek)
            }
        )
        let existing: [SessionHistory]
        do {
            existing = try context.fetch(descriptor)
        } catch {
            print("⚠️ Failed to fetch existing SessionHistory: \(error)")
            existing = []
        }

        // Finishing again: Complete on a session opened already finished, or one opened again by Add Set / Add Exercise after its finish.
        let wasCompleted = session.status == .completed
        let firstFinish = !wasCompleted && existing.isEmpty

        // `persist` stamped when the work ended (the last planned row). Only a session that reached this point without that stamp takes "now".
        stampWorkEnded()
        session.status = .completed
        markReadinessFinished()       // the last answer before this point is the answer
        // What was typed and never logged (an extra row) is dropped, on screen too, so a later save cannot put it back.
        for e in exercises.indices {
            for s in exercises[e].sets.indices { exercises[e].sets[s].draft = SetDraft() }
        }
        session.clearSetDrafts()

        // Carry-forward, with the session's final answers. The first finish may adopt a baseline and regulate volume; finishing again
        // never does. A session that was completed already had this pass at its last save (`persist`), as before.
        if !wasCompleted {
            PlanMemoryEngine(context: context).carryForwardPlans(from: session, adoptBaseline: firstFinish, regulateVolume: firstFinish, now: Self.clock())
            // Stale placeholder loads (incomplete or missing evidence in a chain): the same rule as the startup backfill.
            PlaceholderRefresh.afterCompletion(in: context)
            writeShortItemEndings(using: context)
        }

        let recap = shownRecap ?? buildRecap(using: context)

        // Build the exercises payload for history
        let historyExercises = recap.exercises.enumerated().map { index, ex in
            SessionHistoryExercise(
                name: ex.name,
                primaryMuscle: ex.primaryMuscle,
                sets: ex.sets,
                reps: ex.reps,
                volume: ex.volume,
                order: index
            )
        }

        let dayLabelSnapshot = session.dayLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDayLabelSnapshot = (dayLabelSnapshot?.isEmpty == false) ? dayLabelSnapshot : nil

        let mesoBlockId = session.meso?.id
        let mesoBlockNameSnapshot = session.meso?.name

        if let existingHistory = existing.first {
            // Update the existing record instead of creating a duplicate
            existingHistory.title = recap.title
            existingHistory.subtitle = recap.subtitle
            existingHistory.totalExercises = recap.exerciseCount
            existingHistory.totalSets = recap.setCount
            existingHistory.totalVolume = recap.totalVolume
            existingHistory.date = session.date
            existingHistory.sessionId = existingHistory.sessionId ?? session.id
            existingHistory.mechanicalLoad = MechanicalLoadHealthKitService.calculateMechanicalLoad(from: session)
            existingHistory.dayLabelSnapshot = normalizedDayLabelSnapshot
            // Replacing the list only detaches the old rows (the cascade fires when the history row is deleted, not here): delete them,
            // or every finish-again leaves them in the store with no parent.
            for old in existingHistory.exercises { context.delete(old) }
            existingHistory.exercises = historyExercises
            existingHistory.mesoBlockId = mesoBlockId
            existingHistory.mesoBlockNameSnapshot = mesoBlockNameSnapshot
        } else {
            // First time completing this session → insert a new history row
            let history = SessionHistory(
                date: session.date,
                weekIndex: recap.weekIndex,
                title: recap.title,
                subtitle: recap.subtitle,
                totalExercises: recap.exerciseCount,
                totalSets: recap.setCount,
                totalVolume: recap.totalVolume,
                sessionId: session.id,
                dayLabelSnapshot: normalizedDayLabelSnapshot,
                mechanicalLoad: MechanicalLoadHealthKitService.calculateMechanicalLoad(from: session),
                mesoBlockId: mesoBlockId,
                mesoBlockNameSnapshot: mesoBlockNameSnapshot,
                exercises: historyExercises
            )

            context.insert(history)
        }

        try context.save()
        print("✅ SessionHistory saved/updated")
        // Automatic backup: a session was just completed.
        AutoBackupService.shared.sessionCompleted(container: context.container)
        // ✅ Link Apple Health workout + pull metrics after completion is saved.
        Task { @MainActor in
            await HealthKitWorkoutSummarySyncService
                .syncForCompletedSession(session, in: context)
            HealthKitWorkoutSummarySyncService.scheduleReread(of: session, in: context)
        }
        // ✅ Project mechanical load for HealthDashboard (idempotent day-total).
        MechanicalLoadProjector.projectDay(session.completedAt ?? session.date, in: context)
    }
} // ← closes SessionScreenViewModel

// MARK: - Integration with real Session model

extension SessionScreenViewModel {
    /// The card for one item: its rows, their plan and what each Load field starts with. A normal open and "Add exercise" both use it.
    static func makeExercise(_ item: SessionItem, in session: Session, unit: LoadUnit,
                             customExercises: [CustomExercise]) -> UISessionExercise {
        let isBodyweight = ExerciseCatalog.isBodyweight(exerciseId: item.exerciseId, customExercises: customExercises)
        let catalogExercise = ExerciseCatalog.all.first(where: { $0.id == item.exerciseId })
        let name = {
            if let snapshot = item.exerciseNameSnapshot?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !snapshot.isEmpty {
                return snapshot
            }
            return catalogExercise?.name ?? ExerciseCatalog.displayName(for: item.exerciseId)
        }()

        // Every stored set is shown. The six-set limit is on adding one (`addSet`), not on showing or saving what the item has.
        let targetSets = max(1, item.targetSets)
        let baseReps = item.targetReps
        let baseLoad = item.suggestedLoad
        let baseRIR = item.targetRIR

        // We currently support up to 4 sets in the logger UI
        let drafts = SetDraft.decode(item.setDrafts)
        // Keeps “3-to-grow, 1-to-know” UI baseline; top rows ride at the tail. A typed-in row is always shown again.
        // A logged or skipped row is always shown, whatever the set count says.
        let lastLogged = max(item.actualReps.lastIndex { $0 > 0 }.map { $0 + 1 } ?? 0,
                             item.restPausePatternsBySet.lastIndex(of: "SKIP").map { $0 + 1 } ?? 0)
        let setCount = max(4, targetSets + item.topCount, drafts.keys.max() ?? 0, lastLogged)
        var uiSets: [UISessionSet] = []
        uiSets.reserveCapacity(setCount)

        for idx in 0..<setCount {
            let setIndex = idx + 1
            let isTop = item.isTopRow(idx)
            let isPlannedWorkingSet = setIndex <= targetSets || isTop

            // ---- Planned values ----
            let plannedReps: Int = {
                if idx < item.plannedRepsBySet.count, item.plannedRepsBySet[idx] > 0 {
                    return item.plannedRepsBySet[idx]
                } else {
                    return isTop ? (item.topRepMin ?? baseReps) : baseReps
                }
            }()

            let plannedLoad: Double = {
                if idx < item.plannedLoadsBySet.count, item.plannedLoadsBySet[idx] > 0 {
                    return item.plannedLoadsBySet[idx]
                } else {
                    // A top row never borrows the back-off load: no plan = no suggestion.
                    return isPlannedWorkingSet && !isTop ? baseLoad : 0.0
                }
            }()

            // A stored 0 is the Program tab's array padding, not a prescription: treat it as
            // unset and show the base RIR (same rule as ProgramDayDetailView's RIR binding).
            let plannedRIR: Int? = {
                if idx < item.plannedRIRsBySet.count, item.plannedRIRsBySet[idx] > 0 {
                    return item.plannedRIRsBySet[idx]
                }
                return isTop ? (item.topRIR ?? baseRIR) : baseRIR
            }()

            // ---- Actual values (read back from SwiftData) ----
            let actualReps: Int? = {
                if idx < item.actualReps.count, item.actualReps[idx] > 0 {
                    return item.actualReps[idx]
                }
                return nil
            }()

            let actualLoad: Double? = {
                guard idx < item.actualLoads.count else { return nil }
                let stored = item.actualLoads[idx]
                if stored > 0 { return stored }
                // If reps exist, allow BW/no-load work to be represented as 0
                if stored == 0, actualReps != nil { return 0 }
                return nil
            }()

            let actualRIR: Int? = {
                // Only treat actual RIR as real if the set itself was actually logged.
                guard actualReps != nil || actualLoad != nil else { return nil }

                return RIREntry.recorded(item, at: idx)
            }()

            // ---- RP flags/patterns ----
            let rpUsed: Bool = {
                if idx < item.usedRestPauseFlags.count { return item.usedRestPauseFlags[idx] }
                return false
            }()

            let rpPatternRaw: String = {
                if idx < item.restPausePatternsBySet.count { return item.restPausePatternsBySet[idx] }
                return ""
            }()

            let isSkipped = (rpPatternRaw == "SKIP")
            let rpPattern = isSkipped ? "" : rpPatternRaw
            // ---- Drop set flags/patterns ----
            let dropUsed: Bool = {
                if idx < item.dropSetPatternsBySet.count {
                    return !item.dropSetPatternsBySet[idx].isEmpty
                }
                return false
            }()

            let dropEntries: [DropSetEntry] = {
                if idx < item.dropSetPatternsBySet.count {
                    return DropSetEntry.parse(from: item.dropSetPatternsBySet[idx], unit: unit)
                }
                return []
            }()

            // ---- Feedback + pump ----
                            let feedback: SetFeedback = {
                                guard idx < item.setFeedbackBySet.count else { return .none }
                                return SetFeedback(rawValue: item.setFeedbackBySet[idx]) ?? .none
                            }()

                            let pumpRating: PumpRating = {
                                guard idx < item.pumpRatingsBySet.count else { return .none }
                                return PumpRating(rawValue: item.pumpRatingsBySet[idx]) ?? .none
                            }()

                            // ---- Status ----
                            let status: SetStatus = {
                                if isSkipped {
                                    switch feedback {
                                    case .pain: return .skippedPain
                                    case .soreness: return .skippedSoreness
                                    case .disruption: return .skippedDisruption
                                    case .fatigue: return .skippedFatigue
                                    case .none: return .skipped
                                    }
                                } else if let reps = actualReps, reps > 0 {
                                    return .completed
                                } else {
                                    return .notStarted
                                }
                            }()

            var uiSet = UISessionSet(
                                    index: setIndex,
                                    exerciseId: item.exerciseId,
                                    plannedLoad: plannedLoad,
                                    plannedReps: plannedReps,
                                    plannedRIR: plannedRIR,
                                    actualLoad: actualLoad,
                                    actualReps: actualReps,
                                    actualRIR: actualRIR,
                                    status: status,
                                    usedRestPause: rpUsed,
                                    restPausePattern: rpPattern,
                                    usedDropSet: dropUsed,
                                    dropSets: dropEntries,
                                    pumpRating: pumpRating,
                                    isTop: isTop,
                                    unit: unit,
                                    emptyLoadWhenUnplanned: isPlannedWorkingSet && !isBodyweight,
                                    isBodyweight: isBodyweight
                                )
            if uiSet.isOpen {
                // Switches an earlier build stored on a set it never logged are drafts too.
                if uiSet.usedRestPause { uiSet.draft.restPause = true }
                if !uiSet.restPausePattern.isEmpty { uiSet.draft.restPausePattern = uiSet.restPausePattern }
                if uiSet.usedDropSet {
                    uiSet.draft.dropSet = true
                    uiSet.draft.drops = uiSet.dropSets.map { .init(load: $0.loadText, reps: $0.repsText) }
                    uiSet.draft.unit = unit.rawValue
                }
                if let stored = drafts[setIndex] { uiSet.apply(stored) }
            }
            uiSets.append(uiSet)
        }

        let detail: String

        let setsText = "\(item.targetSets) sets"
        let repsText = "\(baseReps) reps"
        let rirText = EffortTracking.aimText(baseRIR)

        detail = EffortTracking.joined(["Week \(session.weekIndex)", catalogExercise?.primaryMuscle.rawValue.capitalized, setsText, repsText, rirText])

        return UISessionExercise(
            exerciseId: item.exerciseId,
            name: name,
            detail: detail,
            weekInMeso: session.weekIndex,

            waveRaw: item.waveRaw,
            priorityRaw: item.priorityRaw,
            setMin: item.setMin,
            setMax: item.setMax,
            repMin: item.repMin,
            repMax: item.repMax,
            targetRIRMin: item.targetRIRMin,
            targetRIRMax: item.targetRIRMax,
            intensifierRaw: item.intensifierRaw,
            intensifierNotes: item.intensifierNotes,
            prescriptionNotes: item.prescriptionNotes,

            targetSets: item.targetSets,
            sets: uiSets,
            coachMessage: CoachNoteHygiene.visibleNote(of: item, unit: unit) ?? "",
            itemID: item.id,
            topRepMin: item.topRepMin,
            topRepMax: item.topRepMax,
            sessionNote: item.sessionNote ?? ""
        )
    }

    convenience init(session: Session) {
        let unit: LoadUnit = session.modelContext.flatMap { try? $0.fetch(FetchDescriptor<UserProfile>()).first?.loadUnit } ?? .lb
        let title = session.date.formatted(date: .abbreviated, time: .omitted)
        let subtitle = session.weekDayLabel
        let items = session.items.sorted { $0.order < $1.order }

        // Legacy items may predate SessionItem.id; the UI rows key on it, so backfill (saved with the next persist).
        for item in items where item.id == nil { item.id = UUID() }

        // The saved records, read once: whether a row waits for a load is decided by them, as on the card.
        let customExercises = session.modelContext.flatMap { try? $0.fetch(FetchDescriptor<CustomExercise>()) } ?? []

        let exercises = items.map { Self.makeExercise($0, in: session, unit: unit, customExercises: customExercises) }

        self.init(
            session: session,
            title: title,
            subtitle: subtitle,
            exercises: exercises
        )
        self.loadUnit = unit
    }
}

// MARK: - UI Models

enum SetStatus: Equatable {
    case notStarted
    case inProgress
    case completed
    case skipped
    case skippedPain
    case skippedSoreness
    case skippedDisruption
    case skippedFatigue

    var isAnySkip: Bool {
        switch self {
        case .skipped, .skippedPain, .skippedSoreness, .skippedDisruption, .skippedFatigue: return true
        default: return false
        }
    }

    var feedbackValue: SetFeedback {
        switch self {
        case .skippedPain: return .pain
        case .skippedSoreness: return .soreness
        case .skippedDisruption: return .disruption
        case .skippedFatigue: return .fatigue
        default: return .none
        }
    }

    var displayLabel: String {
        switch self {
        case .skipped: return "Skipped"
        case .skippedPain: return "Pain"
        case .skippedSoreness: return "Soreness"
        case .skippedDisruption: return "Disruption"
        case .skippedFatigue: return "Fatigue"
        default: return ""
        }
    }

    var displayColor: Color {
        switch self {
        case .skipped: return .orange
        case .skippedPain: return .red
        case .skippedSoreness: return .yellow
        case .skippedDisruption: return .orange
        case .skippedFatigue: return .purple
        default: return .secondary
        }
    }
}


struct UISessionExercise: Identifiable {
    let id: UUID

    var exerciseId: String
    var name: String
    var detail: String

    var weekInMeso: Int

    var weekIndex: Int {
        get { weekInMeso }
        set { weekInMeso = newValue }
    }

    var waveRaw: String?
    var priorityRaw: String?

    var setMin: Int?
    var setMax: Int?
    var repMin: Int?
    var repMax: Int?
    var targetRIRMin: Int?
    var targetRIRMax: Int?
    var intensifierRaw: String?
    var intensifierNotes: String?
    var prescriptionNotes: String?

    var targetSets: Int
    /// Set by `addSet` for the one save that records the new count.
    var setCountChanged = false
    var sets: [UISessionSet]
    var coachMessage: String
    /// The optional note for this exercise in this session (`SessionItem.sessionNote`).
    var sessionNote: String = ""

    /// Identity of the SwiftData item this row shows (`SessionItem.id`). Survives swaps, which change `exerciseId`.
    var itemID: UUID?

    var setsText: String {
        if let min = setMin, let max = setMax {
            return min == max ? "\(min) sets" : "\(min)–\(max) sets"
        }
        return "\(targetSets) sets"
    }

    var repsText: String {
        if let min = repMin, let max = repMax {
            return min == max ? "\(min) reps" : "\(min)–\(max) reps"
        }
        if let first = sets.first { return "\(first.plannedReps) reps" }
        return "—"
    }

    /// The planned effort as text for the current mode: "2–3 RIR" (Detailed), "Easy–Solid" (Simple), nil (Off).
    var rirText: String? {
        if let min = targetRIRMin, let max = targetRIRMax { return EffortTracking.aimRangeText(min, max) }
        if let first = sets.first, let rir = first.plannedRIR { return EffortTracking.aimText(rir) }
        return EffortTracking.mode == .detailed ? "aim: —" : nil
    }

    var prescriptionDetailLine: String {
        EffortTracking.joined(["Week \(weekIndex)", setsText, repsText, rirText])
    }

    /// Top-set rep range (nil on an exercise with no top set).
    var topRepMin: Int?
    var topRepMax: Int?

    var topCount: Int { sets.filter(\.isTop).count }

    /// A planned row: a back-off within targetSets, or a top row.
    func isPlannedRow(_ set: UISessionSet) -> Bool { set.index <= targetSets || set.isTop }

    /// Rows in display order: top rows first, then the back-offs and extras. Storage order (index)
    /// is unchanged; the role comes from the row, never from when it was logged.
    var displaySets: [UISessionSet] { sets.filter(\.isTop) + sets.filter { !$0.isTop } }

    /// The note for a completed item that logged fewer sets than planned (nil otherwise).
    var shortItemNote: String? { shortItemNote(ending: nil) }

    func shortItemNote(ending: String?) -> String? {
        guard isComplete else { return nil }
        let planned = sets.filter { isPlannedRow($0) }
        return CoachingEngine.shortItemNote(
            planned: planned.count,
            logged: planned.filter { $0.status == .completed }.count,
            skips: planned.filter { $0.status.isAnySkip }.map { $0.status.feedbackValue },
            ending: ending)
    }

    var isComplete: Bool {
        let workingSets = sets.filter { isPlannedRow($0) }
        guard !workingSets.isEmpty else { return false }
        return workingSets.allSatisfy { $0.status == .completed || $0.status.isAnySkip }
    }

    init(
        exerciseId: String,
        name: String,
        detail: String,
        weekInMeso: Int,
        waveRaw: String? = nil,
        priorityRaw: String? = nil,
        setMin: Int? = nil,
        setMax: Int? = nil,
        repMin: Int? = nil,
        repMax: Int? = nil,
        targetRIRMin: Int? = nil,
        targetRIRMax: Int? = nil,
        intensifierRaw: String? = nil,
        intensifierNotes: String? = nil,
        prescriptionNotes: String? = nil,
        targetSets: Int,
        sets: [UISessionSet],
        coachMessage: String = "",
        itemID: UUID? = nil,
        topRepMin: Int? = nil,
        topRepMax: Int? = nil,
        sessionNote: String = ""
    ) {
        self.topRepMin = topRepMin
        self.topRepMax = topRepMax
        // The card's identity is its item's: two rows of one lift are two cards. A row with no item
        // derives a stable UUID from exerciseId, so ForEach identity is consistent across republishes.
        self.id = itemID ?? UUID(uuidString: exerciseId) ?? {
            let hash = exerciseId.utf8.reduce(UInt64(14695981039346656037)) { acc, byte in
                (acc ^ UInt64(byte)) &* 1099511628211
            }
            let a = UInt32(hash & 0xFFFFFFFF)
            let b = UInt32((hash >> 32) & 0xFFFFFFFF)
            return UUID(uuid: (
                UInt8(a & 0xFF), UInt8((a >> 8) & 0xFF),
                UInt8((a >> 16) & 0xFF), UInt8((a >> 24) & 0xFF),
                UInt8(b & 0xFF), UInt8((b >> 8) & 0xFF),
                0x40 | UInt8((b >> 16) & 0x0F), UInt8((b >> 24) & 0xFF),
                0x80 | UInt8(a & 0x3F), UInt8((a >> 8) & 0xFF),
                UInt8((a >> 16) & 0xFF), UInt8((a >> 24) & 0xFF),
                UInt8(b & 0xFF), UInt8((b >> 8) & 0xFF),
                UInt8((b >> 16) & 0xFF), UInt8((b >> 24) & 0xFF)
            ))
        }()

        self.exerciseId = exerciseId
        self.name = name
        self.detail = detail
        self.weekInMeso = weekInMeso
        self.waveRaw = waveRaw
        self.priorityRaw = priorityRaw
        self.setMin = setMin
        self.setMax = setMax
        self.repMin = repMin
        self.repMax = repMax
        self.targetRIRMin = targetRIRMin
        self.targetRIRMax = targetRIRMax
        self.intensifierRaw = intensifierRaw
        self.intensifierNotes = intensifierNotes
        self.prescriptionNotes = prescriptionNotes
        self.targetSets = max(1, targetSets)
        self.sets = sets.sorted { $0.index < $1.index }
        self.coachMessage = coachMessage
        self.sessionNote = sessionNote
        self.itemID = itemID
    }
}



struct UISessionSet: Identifiable {
    var id: Int { index }
    var index: Int
    /// This row is a top set (role comes from the row).
    var isTop: Bool = false
    
    var plannedLoad: Double
    var plannedReps: Int
    let plannedRIR: Int?
    
    var actualLoad: Double?
    var actualReps: Int?
    var actualRIR: Int?
    
    var status: SetStatus
    var usedRestPause: Bool
    var restPausePattern: String
    var usedDropSet: Bool
    var dropSets: [DropSetEntry]
    var pumpRating: PumpRating
    
    /// The unit the *Text fields below are shown in (loads themselves are stored lb).
    var unit: LoadUnit = .lb

    var plannedLoadText: String
    var plannedRepsText: String
    var actualLoadText: String
    /// A planned working set of a loadable lift: with no planned load and nothing typed, Log waits for a load.
    var requiresLoadEntry = false
    var actualRepsText: String

    /// The set as logged, held while "Edit set" is open (nil otherwise). See `SessionViewModel.editSet`.
    struct EditSnapshot {
        var status: SetStatus
        var actualLoad: Double?
        var actualReps: Int?
        var actualRIR: Int?
        var actualLoadText: String
        var actualRepsText: String
        var usedRestPause: Bool
        var restPausePattern: String
        var usedDropSet: Bool
        var dropSets: [DropSetEntry]
    }
    var editSnapshot: EditSnapshot?
    /// What the lifter typed or switched on while this set was not logged (empty once it is).
    var draft = SetDraft()
    var isLogged: Bool { status == .completed }
    var isOpen: Bool { !isLogged && !status.isAnySkip }
    var isEditing: Bool { editSnapshot != nil }

    mutating func beginEdit() {
        guard editSnapshot == nil else { return }
        editSnapshot = EditSnapshot(status: status, actualLoad: actualLoad, actualReps: actualReps, actualRIR: actualRIR,
                                    actualLoadText: actualLoadText, actualRepsText: actualRepsText,
                                    usedRestPause: usedRestPause, restPausePattern: restPausePattern,
                                    usedDropSet: usedDropSet, dropSets: dropSets)
    }

    mutating func cancelEdit() {
        guard let snap = editSnapshot else { return }
        status = snap.status
        actualLoad = snap.actualLoad; actualReps = snap.actualReps; actualRIR = snap.actualRIR
        actualLoadText = snap.actualLoadText; actualRepsText = snap.actualRepsText
        usedRestPause = snap.usedRestPause; restPausePattern = snap.restPausePattern
        usedDropSet = snap.usedDropSet; dropSets = snap.dropSets
        editSnapshot = nil
    }

    /// What the store should hold: the set as logged while an edit is open, the live values otherwise.
    var persistedView: UISessionSet {
        guard isEditing else { return self }
        var copy = self
        copy.cancelEdit()
        return copy
    }

    init(
        index: Int,
        exerciseId: String,
        plannedLoad: Double,
        plannedReps: Int,
        plannedRIR: Int?,
        actualLoad: Double? = nil,
        actualReps: Int? = nil,
        actualRIR: Int? = nil,
        status: SetStatus = .notStarted,
        usedRestPause: Bool = false,
        restPausePattern: String = "",
        usedDropSet: Bool = false,
        dropSets: [DropSetEntry] = [],
        pumpRating: PumpRating = .none,
        isTop: Bool = false,
        unit: LoadUnit = .lb,
        emptyLoadWhenUnplanned: Bool = false,
        isBodyweight: Bool? = nil
    ) {
        self.unit = unit
        self.requiresLoadEntry = emptyLoadWhenUnplanned
        self.isTop = isTop
        self.index = index
        self.plannedLoad = plannedLoad
        self.plannedReps = plannedReps
        self.plannedRIR = plannedRIR
        self.actualLoad = actualLoad
        self.actualReps = actualReps
        self.actualRIR = actualRIR
        self.status = status
        self.usedRestPause = usedRestPause
        self.restPausePattern = restPausePattern
        self.usedDropSet = usedDropSet
        self.dropSets = dropSets
        self.pumpRating = pumpRating
        let planLoadString: String
        if plannedLoad == 0 {
            planLoadString = "0"
        } else {
            planLoadString = LoadFormatter(unit: unit).oneDecimal(plannedLoad)
        }
        
        self.plannedLoadText = planLoadString
        self.plannedRepsText = "\(plannedReps)"
        
        if let actualLoad {
            self.actualLoadText = LoadFormatter(unit: unit).oneDecimal(actualLoad)
        } else if isBodyweight ?? ExerciseCatalog.isBodyweight(exerciseId: exerciseId) {
            // BW: no external load entered = bodyweight-only. Store 0 so effectiveLoad() returns bodyweight at read time.
            // LANDMINE: weighted-BW (belt plate) support, when built, must seed the added-weight value here instead of 0.
            self.actualLoadText = "0"
        } else if emptyLoadWhenUnplanned && plannedLoad <= 0 {
            // A planned working set with no load: the Load field starts empty (the "No recent history" prompt shows), so a 0 is never
            // logged by default; a lifter who means 0 types it.
            self.actualLoadText = ""
        } else {
            self.actualLoadText = planLoadString
        }
        
        if let actualReps {
            self.actualRepsText = "\(actualReps)"
        } else {
            self.actualRepsText = "\(plannedReps)"
        }
    }
    
    /// Puts a stored draft back on an unlogged row, in the unit now shown.
    mutating func apply(_ stored: SetDraft) {
        draft = stored
        let typedUnit = stored.unit.flatMap(LoadUnit.init(rawValue:)) ?? unit
        if let text = stored.loadText {
            actualLoadText = typedUnit == unit || text.isEmpty ? text : (stored.load.map { LoadFormatter(unit: unit).oneDecimal($0) } ?? text)
            actualLoad = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : stored.load
        }
        if let text = stored.repsText { actualRepsText = text; actualReps = stored.reps }
        if let rir = stored.rir { actualRIR = rir }
        if let on = stored.restPause { usedRestPause = on }
        if let pattern = stored.restPausePattern { restPausePattern = pattern }
        if let on = stored.dropSet { usedDropSet = on }
        if let drops = stored.drops {
            dropSets = drops.map { drop in
                let entry = DropSetEntry(loadText: drop.load, repsText: drop.reps)
                guard typedUnit != unit else { return entry }
                return DropSetEntry.parse(from: entry.serialized(unit: typedUnit), unit: unit).first ?? entry
            }
        }
        // The draft now reads in the unit shown, so a later edit of another field does not mislabel these texts.
        guard typedUnit != unit else { return }
        if draft.loadText != nil { draft.loadText = actualLoadText }
        if draft.drops != nil { draft.drops = dropSets.map { .init(load: $0.loadText, reps: $0.repsText) } }
        draft.unit = unit.rawValue
    }

    var plannedDescription: String {
        if plannedLoad == 0 && plannedReps == 0 {
            return "—"
        }
        
        let base = "\(LoadFormatter(unit: unit).number(plannedLoad)) × \(plannedReps)"
        if let plannedRIR, EffortTracking.mode != .off {
            return base + EffortTracking.plannedSuffix(plannedRIR)
        } else {
            return base
        }
    }
    /// "OPTIONAL EXTRA SET  6-8 reps @ 2 RIR": the line for the spare row past the planned set count (no load).
    static func extraSetLabel(repRange: RepRange, rir: Int?) -> String {
        let reps = repRange.min == repRange.max ? "\(repRange.min)" : "\(repRange.min)-\(repRange.max)"
        let rirText = EffortTracking.plannedSuffix(rir)
        return "OPTIONAL EXTRA SET  \(reps) reps\(rirText)"
    }

    func plannedDescription(with repRange: RepRange, isBodyweight: Bool = false) -> String {
        if plannedLoad == 0 && plannedReps == 0 { return "—" }

        let loadText: String
        if plannedLoad == 0 {
            loadText = isBodyweight ? "BW" : "—"
        } else {
            loadText = LoadFormatter(unit: unit).oneDecimal(plannedLoad)
        }
        
        // Show range with the top flagged as the goal when min and max differ,
        // otherwise show the single target (no range to climb → no "· goal").
        let repsText: String
        if repRange.min != repRange.max {
            repsText = "\(repRange.min)–\(repRange.max) · goal \(repRange.max)"
        } else {
            repsText = "\(plannedReps)"
        }
        
        return "\(loadText) × \(repsText)" + EffortTracking.plannedSuffix(plannedRIR)
            }
        }


        // MARK: - Readiness row

/// "How are you today?" — one tap, no sheet. Every tap is saved at once; the row then becomes the one-line answer.
private struct ReadinessRow: View {
    @ObservedObject var viewModel: SessionScreenViewModel
    let context: ModelContext
    /// The Finish step's copy of the question: no x (the sheet has Skip and Continue).
    var finishStep = false

    var body: some View {
        let _ = viewModel.readinessRevision
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(finishStep ? "How were you today?" : (viewModel.readinessEditing ? "Change how you feel" : "How are you today?"))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !finishStep {
                    Button { viewModel.dismissReadiness() } label: {
                        if viewModel.readinessEditing {
                            Text("Done").font(.subheadline.weight(.semibold))
                        } else {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(viewModel.readinessEditing ? "Done" : "Dismiss")
                }
            }
            // Wraps under itself on the narrowest screens and at the largest text sizes.
            ChipFlowLayout {
                chip("Normal", on: viewModel.readinessAnswered && viewModel.selectedReasons.isEmpty && !viewModel.shortOnTimeSelected) { viewModel.answerNormal(using: context) }
                chip(ReadinessReason.stressed.label, on: viewModel.selectedReasons.contains(.stressed)) { viewModel.toggle(.stressed, using: context) }
                chip(ReadinessReason.poorSleep.label, on: viewModel.selectedReasons.contains(.poorSleep)) { viewModel.toggle(.poorSleep, using: context) }
                chip(ReadinessReason.runDown.label, on: viewModel.selectedReasons.contains(.runDown)) { viewModel.toggle(.runDown, using: context) }
                chip(ReadinessReason.irritable.label, on: viewModel.selectedReasons.contains(.irritable)) { viewModel.toggle(.irritable, using: context) }
                chip("Short on time", on: viewModel.shortOnTimeSelected) { viewModel.toggleShortOnTime(using: context) }
            }
            Text("Just a note on today: the plan doesn't change for it.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .accessibilityIdentifier("readinessRow")
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Capsule().fill(on ? Color.accentColor : Color(.tertiarySystemFill)))
                .foregroundStyle(on ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The saved answer as one line: "Feeling: Normal · Change". It stacks at accessibility text sizes.
private struct ReadinessSummaryLine: View {
    @ObservedObject var viewModel: SessionScreenViewModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let _ = viewModel.readinessRevision
        let change = Button("Change") { viewModel.beginChangingReadiness() }
            .font(.subheadline.weight(.semibold))
            .accessibilityIdentifier("readinessChange")
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    Text(viewModel.readinessSummaryLine).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    change
                }
            } else {
                HStack(spacing: 6) {
                    Text(viewModel.readinessSummaryLine).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    Text("·").foregroundStyle(.secondary)
                    change
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .accessibilityIdentifier("readinessSummary")
    }
}

/// "Reduced session": one switch, on the screen until Finish. Saved at once.
private struct ReducedSessionToggle: View {
    @ObservedObject var viewModel: SessionScreenViewModel
    let context: ModelContext

    var body: some View {
        let _ = viewModel.readinessRevision
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { viewModel.isReduced }, set: { viewModel.setReduced($0, using: context) })) {
                Text("Reduced session").font(.subheadline.weight(.semibold))
            }
            .accessibilityIdentifier("reducedSessionToggle")
            if viewModel.isReduced {
                Text(ReducedSession.explainer).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .accessibilityIdentifier("reducedSessionRow")
    }
}

/// The Finish step's question, when nothing was answered: shown before the recap (and so before the completion is written).
private struct ReadinessFinishSheet: View {
    @ObservedObject var viewModel: SessionScreenViewModel
    let context: ModelContext
    let onContinue: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Before you finish").font(.headline)
                ReadinessRow(viewModel: viewModel, context: context, finishStep: true)
                // Run down chosen: the reduced-session offer sits here.
                let _ = viewModel.readinessRevision
                if viewModel.selectedReasons.contains(.runDown) {
                    ReducedSessionToggle(viewModel: viewModel, context: context)
                }
                // Labels never wrap mid-word: at accessibility sizes the two buttons stack, each the full width.
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Button { onContinue() } label: {
                        Text("Continue").lineLimit(1).fixedSize().frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("readinessFinishContinue")
                    Button { viewModel.dismissReadiness(); onContinue() } label: {
                        Text("Skip").lineLimit(1).fixedSize().frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("readinessFinishSkip")
                }
            }
            .padding(16)
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .accessibilityIdentifier("readinessFinishSheet")
    }
}

/// A left-aligned row of chips that wraps onto more lines when it does not fit.
private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 8

    private func rows(_ subviews: Subviews, width: CGFloat) -> (positions: [CGPoint], size: CGSize) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        var positions: [CGPoint] = []
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (positions, CGSize(width: maxX, height: y + rowHeight))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laid = rows(subviews, width: bounds.width)
        for (sub, p) in zip(subviews, laid.positions) {
            sub.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }
}

// MARK: - Recap Types + Sheet
    
    struct SessionRecap: Identifiable {
        let id = UUID()
        let date: Date
        let weekIndex: Int
        let title: String
        let subtitle: String
        let exercises: [SessionRecapExercise]
        /// The one-time lifter-level effort note (nil unless the lifter's ratings are all 0).
        var effortNote: String? = nil
        /// "vs last time": today against the last same-wave session (display only; nil hides the section).
        var comparison: SessionRecapComparison? = nil
        
        var exerciseCount: Int {
            exercises.count
        }
        
        var setCount: Int {
            exercises.reduce(0) { $0 + $1.sets }
        }
        
        var totalVolume: Double {
            exercises.reduce(0) { $0 + $1.volume }
        }
        
        /// Total reps logged across all exercises.
        var totalReps: Int {
            exercises.reduce(0) { $0 + $1.reps }
        }
        
        /// Last-set RIR values for exercises that have them.
        private var lastSetRIRs: [Int] {
            exercises.compactMap { $0.lastSetRIR }
        }
        
        /// Average last-set RIR for the session.
        var averageLastSetRIR: Double? {
            guard !lastSetRIRs.isEmpty else { return nil }
            let sum = lastSetRIRs.reduce(0, +)
            return Double(sum) / Double(lastSetRIRs.count)
        }
        
        /// Minimum and maximum last-set RIR.
        var minLastSetRIR: Int? { lastSetRIRs.min() }
        var maxLastSetRIR: Int? { lastSetRIRs.max() }
        
        /// Best estimated 1RM across all exercises (top set only).
        var bestE1RM: Double? {
            exercises.compactMap { $0.topE1RM }.max()
        }

        /// Mechanical load: intensity-weighted volume across all sets.
        /// Formula: Σ (load × reps × relative_intensity) where relative_intensity = load / e1RM
        var mechanicalLoad: Double {
            var total = 0.0
            for exercise in exercises {
                guard let item = exercise.sessionItem else { continue }
                let setCount = min(item.actualLoads.count, item.actualReps.count)
                for idx in 0..<setCount {
                    let load = item.actualLoads[idx]
                    let reps = item.actualReps[idx]
                    guard load > 0, reps > 0 else { continue }
                    let e1rm = E1RMCalculator.e1RM(load: load, reps: reps)
                    guard e1rm > 0 else { continue }
                    total += load * Double(reps) * (load / e1rm)
                }
            }
            return total.rounded()
        }
    }
    
    struct SessionRecapExercise: Identifiable {
        let id = UUID()
        let name: String
        let primaryMuscle: String?
        let sets: Int
        let reps: Int
        let volume: Double
        let lastSetRIR: Int?
        let topE1RM: Double?
        let sessionItem: SessionItem?  // ← add
    }
    
    private struct SessionRecapSheet: View {
        @Environment(\.loadUnit) private var unit
        let recap: SessionRecap
        let effortNote: String?
        /// "You flagged poor sleep — the plan didn't change for it." (nil when nothing was flagged)
        let readinessLine: String?
        let onDone: () -> Void
        /// Leave the recap without finishing: back to the session, still in progress.
        let onBack: () -> Void
        /// Accessibility text sizes: the stat grid and the exercise rows become label/value lines instead of columns.
        @Environment(\.dynamicTypeSize) private var typeSize
        private var isAccessibilitySize: Bool { typeSize.isAccessibilitySize }

        /// One label/value pair. Default sizes: label left, value right (as before). Accessibility sizes: stacked, the value
        /// on one line (scaled down a little rather than wrapped), the label free to wrap but never hyphenated.
        @ViewBuilder
        private func statLine(_ label: String, _ value: String, valueFont: Font = .caption, labelFont: Font = .caption) -> some View {
            if isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(labelFont).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(value).font(valueFont).lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    Text(label).font(labelFont).foregroundStyle(.secondary)
                    Spacer()
                    Text(value).font(valueFont)
                }
            }
        }

        private var dateFormatter: DateFormatter {
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .none
            return df
        }
        
        private func e1RMString(_ value: Double?) -> String {
            guard let value else { return "—" }
            return LoadFormatter(unit: unit).whole(value)
        }
        
        var body: some View {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 16) {
                        headerCard

                        if let readinessLine {
                            Text(readinessLine)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding()
                                .recapCardFrame()
                                .background(RoundedRectangle(cornerRadius: 20).fill(Color(.systemBackground)))
                                .accessibilityIdentifier("readinessRecapLine")
                        }

                        if let effortNote {
                            Text(effortNote)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding()
                                .recapCardFrame()
                                .background(RoundedRectangle(cornerRadius: 20).fill(Color(.systemBackground)))
                                .accessibilityIdentifier("lifterEffortNote")
                        }

                        if let comparison = recap.comparison {
                            RecapComparisonCard(comparison: comparison)
                        }

                        // By exercise
                        VStack(alignment: .leading, spacing: 8) {
                            Text("By exercise")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(recap.exercises) { ex in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ex.name)
                                            .font(.body)
                                        if isAccessibilitySize {
                                            VStack(alignment: .leading, spacing: 6) {
                                                statLine("Sets", "\(ex.sets)", valueFont: .body, labelFont: .subheadline)
                                                statLine("Reps", "\(ex.reps)", valueFont: .body, labelFont: .subheadline)
                                                statLine("Volume", Int(ex.volume).formatted(), valueFont: .body, labelFont: .subheadline)
                                                if let top = ex.topE1RM {
                                                    statLine("e1RM", e1RMString(top), valueFont: .body, labelFont: .subheadline)
                                                }
                                            }
                                        } else {
                                            HStack(spacing: 12) {
                                                Text("Sets: \(ex.sets)")
                                                Text("Reps: \(ex.reps)")
                                                Text("Vol: \(Int(ex.volume))")
                                                if let top = ex.topE1RM {
                                                    Text("e1RM: \(e1RMString(top))")
                                                }
                                            }
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.vertical, 8)

                                    if ex.id != recap.exercises.last?.id {
                                        Divider()
                                    }
                                }
                            }
                            .padding()
                            .recapCardFrame()
                            .background(
                                RoundedRectangle(cornerRadius: 20)
                                    .fill(Color(.systemBackground))
                            )
                        }

                        // Load adjustments — shown after exercise summary
                        if !itemsNeedingPrompt.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Load adjustments")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                VStack(spacing: 12) {
                                    ForEach(itemsNeedingPrompt, id: \.exerciseId) { item in
                                        LoadOverridePromptRow(item: item)
                                            .padding()
                                            .recapCardFrame()
                                            .background(
                                                RoundedRectangle(cornerRadius: 20)
                                                    .fill(Color(.systemBackground))
                                            )
                                    }
                                }
                            }
                        }
                    }
                    .padding()
                }
                .navigationTitle("Session Recap")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back") {
                            onBack()
                        }
                        .accessibilityIdentifier("recapBack")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            onDone()
                        }
                    }
                }
            }
            
        }
        
        private var headerCard: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(dateFormatter.string(from: recap.date))
                    .font(.headline)
                
                Text("Week \(recap.weekIndex)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                
                Divider()
                
                // Top row
                if isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 12) {
                        statLine("Exercises", "\(recap.exerciseCount)", valueFont: .headline)
                        statLine("Sets completed", "\(recap.setCount)", valueFont: .headline)
                        statLine("Total volume", Int(recap.totalVolume).formatted(), valueFont: .headline)
                    }
                } else {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Exercises")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(recap.exerciseCount)")
                                .font(.headline)
                        }
                    
                        Spacer()
                    
                        VStack(alignment: .leading) {
                            Text("Sets completed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(recap.setCount)")
                                .font(.headline)
                        }
                    
                        Spacer()
                    
                        VStack(alignment: .leading) {
                            Text("Total volume")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(Int(recap.totalVolume))")
                                .font(.headline)
                        }
                    }
                }

                if recap.mechanicalLoad > 0 {
                    statLine("Mechanical load", LoadFormatter(unit: unit).whole(recap.mechanicalLoad))
                }
                
                if let best = recap.bestE1RM {
                    statLine("Best est. 1RM", e1RMString(best))
                }
                
                if recap.totalReps > 0 {
                    statLine("Total reps", "\(recap.totalReps)")
                }
                
                if EffortTracking.mode == .simple, let avg = recap.averageLastSetRIR,
                   let word = EffortTracking.simpleLabel(for: Int(avg.rounded())) {
                    statLine("Last-set effort", word)
                } else if EffortTracking.mode == .detailed, let avg = recap.averageLastSetRIR {
                    statLine("Avg last-set RIR", String(format: "%.1f", avg))
                }
                
                if EffortTracking.mode == .detailed, let minR = recap.minLastSetRIR, let maxR = recap.maxLastSetRIR {
                    statLine("Last-set RIR range", "\(minR)–\(maxR)")
                }
            }
            .recapCardFrame()
        }
        private var itemsNeedingPrompt: [SessionItem] {
            recap.exercises.compactMap { ex -> SessionItem? in
                guard let item = ex.sessionItem else { return nil }
                let suggested = item.suggestedLoad
                guard suggested > 0 else { return nil }
                let threshold = suggested * 0.85
                let lowSets = item.actualLoads.filter { $0 > 0 && $0 < threshold }.count
                return lowSets >= 2 ? item : nil
            }
        }
    }
    
    // MARK: - Exercise History Sheet (per exercise)
    
    
    
    // MARK: - Mock Data for Previews
    
    extension SessionScreenViewModel {
        static var mock: SessionScreenViewModel {
            let dummySession = Session(
                date: Date(),
                weekIndex: 1,
                items: []
            )
            
            let benchSets = [
                UISessionSet(index: 1, exerciseId: "bench", plannedLoad: 185, plannedReps: 8, plannedRIR: 2),
                UISessionSet(index: 2, exerciseId: "bench", plannedLoad: 185, plannedReps: 8, plannedRIR: 2),
                UISessionSet(index: 3, exerciseId: "bench", plannedLoad: 185, plannedReps: 8, plannedRIR: 2),
                UISessionSet(index: 4, exerciseId: "bench", plannedLoad: 185, plannedReps: 8, plannedRIR: 1)
            ]
            
            let bench = UISessionExercise(
                exerciseId: "bench",
                name: "Barbell Bench Press",
                detail: "Week 1 · Chest · 8–12 reps @ 2–3 RIR",
                weekInMeso: 1,
                
                waveRaw: nil,
                priorityRaw: nil,
                setMin: nil,
                setMax: nil,
                repMin: nil,
                repMax: nil,
                targetRIRMin: nil,
                targetRIRMax: nil,
                intensifierRaw: nil,
                intensifierNotes: nil,
                prescriptionNotes: nil,
                
                targetSets: 3,
                sets: benchSets
            )
            
            return SessionScreenViewModel(
                session: dummySession,
                title: "Nov 26, 2025",
                subtitle: "Week 1",
                exercises: [bench]
            )
        }
    }
    
    // MARK: - Bottom Complete Bar (UI-only)
    
    private struct SessionCompleteBar: View {
        let isEnabled: Bool
        let onComplete: () -> Void
        
        var body: some View {
            VStack(spacing: 10) {
                Divider()
                
                Button(action: onComplete) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Complete")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(isEnabled ? Color.green : Color.gray.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .disabled(!isEnabled)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            .background(.ultraThinMaterial)
        }
    }
    
    // MARK: - Preview
    
    struct SessionView_Previews: PreviewProvider {
        static var previews: some View {
            NavigationStack {
                SessionView()
            }
        }
    }



/// The per-exercise, per-session note: a collapsed "Add a note for this session" row that opens a text field. Saved when focus leaves it.
/// Not carried to later sessions (that is the exercise note's job).
private struct SessionNoteField: View {
    let text: String
    let onTyping: (String) -> Void
    let onCommit: (String) -> Void
    @State private var draft: String = ""
    @State private var open = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if open || !text.isEmpty {
                TextField("Note for this session (not carried forward)", text: $draft, axis: .vertical)
                    .font(.caption)
                    .lineLimit(1...4)
                    .focused($focused)
                    .onAppear { if open && text.isEmpty { focused = true } }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(.secondarySystemBackground)))
                    .onChange(of: draft) { _, typed in onTyping(typed) }
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { onCommit(draft); if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { open = false } }
                    }
            } else {
                Button { open = true } label: {
                    Label("Add a note for this session", systemImage: "square.and.pencil").font(.caption)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 6)
        .onAppear { draft = text }
        // The screen can be left with the field still focused: focus never reports as lost then.
        .onDisappear { if draft != text { onCommit(draft) } }
    }
}


// MARK: - Finished exercises collapse to one row (display only)

/// The manual collapse state of finished exercises: nothing is collapsed until the lifter folds it ("Collapse" on a card, "Collapse done" at the top).
enum DoneCollapse {
    /// At least one finished exercise is still open (the top button then says "Collapse done").
    static func anyOpen<ID: Hashable>(finished: Set<ID>, collapsed: Set<ID>) -> Bool { !finished.isSubset(of: collapsed) }
    /// "Collapse done" folds every finished exercise; with all of them folded the same button ("Show all") opens them again.
    static func toggledAll<ID: Hashable>(finished: Set<ID>, collapsed: Set<ID>) -> Set<ID> {
        anyOpen(finished: finished, collapsed: collapsed) ? collapsed.union(finished) : []
    }
    /// An exercise that is no longer finished (a set was added) drops out of the folded set.
    static func pruned<ID: Hashable>(finished: Set<ID>, collapsed: Set<ID>) -> Set<ID> { collapsed.intersection(finished) }
}

extension UISessionExercise {
    /// Every planned row is logged or skipped and no row is open for editing. Nothing collapses while a set remains, and an
    /// exercise being edited stays open.
    var isCollapsible: Bool { isComplete && !sets.contains { $0.isEditing } }

    /// "3 sets · 135 × 10·9·8" (loads that differ: "135/130 × 10·9·8"; no external load: "10·9·8 reps"), "· 1 skipped" when some planned
    /// sets were skipped, "skipped" when none was logged. Reads the logged sets only.
    var collapsedSummary: String {
        let logged = displaySets.filter { $0.status == .completed }
        let skipped = sets.filter { isPlannedRow($0) && $0.status.isAnySkip }.count
        guard !logged.isEmpty else { return "skipped" }
        let reps = logged.map { String($0.actualReps ?? 0) }.joined(separator: "·")
        var loads: [String] = []
        for set in logged {
            guard let load = set.actualLoad, load > 0 else { continue }
            let text = LoadFormatter(unit: set.unit).compact(load)
            if !loads.contains(text) { loads.append(text) }
        }
        let work = loads.isEmpty ? "\(reps) reps" : "\(loads.joined(separator: "/")) × \(reps)"
        var parts = ["\(logged.count) set\(logged.count == 1 ? "" : "s")", work]
        if skipped > 0 { parts.append("\(skipped) skipped") }
        return parts.joined(separator: " · ")
    }
}
