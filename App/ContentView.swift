import SwiftUI
import SwiftData
import Combine

/// Root router for the app.
/// MainTabView is always the root.
/// If no sessions exist yet, we automatically show onboarding as a sheet.
struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    /// Only whether there is any session: counted, not fetched, on appear and after a save.
    private struct SessionCount { var count = 1; var isEmpty: Bool { count == 0 } }
    @State private var sessions = SessionCount()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showFirstRunOnboarding = false
    @StateObject private var seedGuard = SeedBackupGuard()
    @ObservedObject private var route = AppRoute.shared

    var body: some View {
        MainTabView()
            .injectLoadUnit()
            .seedBackupGuard(seedGuard)
            .sheet(isPresented: $showFirstRunOnboarding) {
                NavigationStack {
                    OnboardingFlowView(onRestore: {
                        // Leave setup for the Restore screen in Settings; the sheet must not sit on top of it.
                        showFirstRunOnboarding = false
                        route.openRestore()
                    }) { result, overrides, finished in
                        // A verified backup first (an empty store has nothing to protect and goes straight through).
                        // The sheet stays up until the program exists; a failure keeps the lifter on the preview.
                        seedGuard.run(container: modelContext.container, cancel: { finished(.cancelled) }) {
                            switch MesoSeedingCoordinator.applyOnboardingResult(
                                result,
                                context: modelContext,
                                overrides: overrides
                            ) {
                            case .success:          finished(.done)
                            case .failure(let e):   finished(.failed(e.message))
                            }
                        }
                    }
                    .navigationTitle("Welcome")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") {
                                showFirstRunOnboarding = false
                            }
                        }
                    }
                }
            }
            .onAppear {
                BackfillCleanFlags().runUnlessClean(\.syncFields) { SyncFieldBackfillService.runIfNeeded(in: modelContext) }
                AppStateBridge.importFromUserDefaultsIfNeeded(in: modelContext)
                AppStateBridge.restoreUserDefaultsFromAppStateIfAvailable(in: modelContext)
                // A block scheduled ahead starts on its start day (no-op when none is due).
                ScheduledBlockService.activateIfDue(context: modelContext)

                // First launch behavior: if there are no sessions yet, show onboarding
                countSessions()
                if sessions.isEmpty && !RestoreActivity.inProgress {
                    showFirstRunOnboarding = true
                }

                requestHealthKitAccessIfNeeded()
                lookAtHealthAgain()
                AutoBackupService.shared.foregrounded(container: modelContext.container)
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    ScheduledBlockService.activateIfDue(context: modelContext)
                    requestHealthKitAccessIfNeeded()
                    lookAtHealthAgain()
                    AutoBackupService.shared.foregrounded(container: modelContext.container)
                }
            }
            // Data arriving (a restore on a new phone rebuilds this view while the store is still empty) ends first-run:
            // the welcome sheet must not sit on top of the restored program.
            .onReceive(DataChanges.shared.changes(of: modelContext.container)) { countSessions() }
            .onChange(of: sessions.isEmpty) { empty in
                if !empty { showFirstRunOnboarding = false }
            }
            // "Set up your program" on Today (no program exists) brings the sheet back.
            .onChange(of: route.onboardingRequests) { _ in showFirstRunOnboarding = true }
            .onChange(of: showFirstRunOnboarding) { showing in
                if !showing { requestHealthKitAccessIfNeeded() }
            }
    }

    /// Counts the store now; the state changes only when the number does.
    @discardableResult private func countSessions() -> Int {
        let count = (try? modelContext.fetchCount(FetchDescriptor<Session>())) ?? 0
        if sessions.count != count { sessions.count = count }
        return count
    }

    /// App open: what Health did not have yet when a recent session was completed.
    private func lookAtHealthAgain() {
        Task { @MainActor in
            await HealthKitWorkoutSummarySyncService.retryRecentUnlinked(in: modelContext)
            await HealthKitWorkoutSummarySyncService.refreshRecentLinked(in: modelContext)
            HealthKitWorkoutSummarySyncService.scheduleRereads(in: modelContext)
        }
    }

    /// HealthKit permissions are requested from here (never from workout completion): after
    /// onboarding, with nothing presented, once per launch. If something is presented the coordinator
    /// defers, and the next active moment tries again.
    private func requestHealthKitAccessIfNeeded() {
        Task { @MainActor in
            // Let sheet transitions settle before probing for presented controllers.
            try? await Task.sleep(nanoseconds: 700_000_000)
            await HealthKitAuthorizationCoordinator.shared.attemptIfNeeded(
                onboardingComplete: !showFirstRunOnboarding && countSessions() > 0,
                isNothingPresented: { PresentationProbe.nothingPresented() }
            )
        }
    }
}

#Preview {
    ContentView()
}
