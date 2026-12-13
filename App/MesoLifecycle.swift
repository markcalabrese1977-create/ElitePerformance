import Foundation
import SwiftData

enum MesoLifecycle {

    // MARK: - UserDefaults keys
    private static let activeStartEpochKey = "meso.activeStartDateEpoch"
    private static let scheduledStartEpochKey = "meso.scheduledStartDateEpoch"
    private static let promptSnoozeEpochKey = "meso.promptSnoozeEpoch" // optional: "not now" snooze

    private static var calendar: Calendar { .current }

    // MARK: - Meso start date picker constraints
    // Shared across all meso-seeding confirmation sites (onboarding, new
    // meso restart, maintenance block) so the picker behaves identically
    // everywhere. Past allows backdating a block already effectively in
    // progress; future allows planning ahead without seeding immediately.
    static var mesoStartDateRange: ClosedRange<Date> {
        let past = calendar.date(byAdding: .day, value: -30, to: .now)!
        let future = calendar.date(byAdding: .day, value: 28, to: .now)!
        return past...future
    }

    static var defaultMesoStartDate: Date {
        calendar.date(byAdding: .day, value: 1, to: .now)! // tomorrow
    }

    // MARK: - Active meso start (metrics cutoff)
    static var activeStartDate: Date {
        let t = UserDefaults.standard.double(forKey: activeStartEpochKey)
        if t > 0 { return Date(timeIntervalSince1970: t) }
        // Default: today if never set
        let today = calendar.startOfDay(for: Date())
        UserDefaults.standard.set(today.timeIntervalSince1970, forKey: activeStartEpochKey)
        return today
    }

    static func setActiveStartDate(_ date: Date) {
        let d0 = calendar.startOfDay(for: date)
        UserDefaults.standard.set(d0.timeIntervalSince1970, forKey: activeStartEpochKey)
    }

    // MARK: - Scheduling
    static var scheduledStartDate: Date? {
        let t = UserDefaults.standard.double(forKey: scheduledStartEpochKey)
        return (t > 0) ? Date(timeIntervalSince1970: t) : nil
    }

    static func scheduleNextMeso(on date: Date) {
        let d0 = calendar.startOfDay(for: date)
        UserDefaults.standard.set(d0.timeIntervalSince1970, forKey: scheduledStartEpochKey)
        // clear snooze when rescheduled
        UserDefaults.standard.removeObject(forKey: promptSnoozeEpochKey)
    }

    static func clearScheduledNextMeso() {
        UserDefaults.standard.removeObject(forKey: scheduledStartEpochKey)
        UserDefaults.standard.removeObject(forKey: promptSnoozeEpochKey)
    }

    // MARK: - Due logic (confirmation guard)
    static func isRolloverDue(today: Date = Date()) -> Bool {
        guard let scheduled = scheduledStartDate else { return false }

        let today0 = calendar.startOfDay(for: today)
        let scheduled0 = calendar.startOfDay(for: scheduled)

        // if "Not now" snooze is set beyond today, don't prompt
        let snoozeT = UserDefaults.standard.double(forKey: promptSnoozeEpochKey)
        if snoozeT > 0 {
            let snoozeDate = Date(timeIntervalSince1970: snoozeT)
            let snooze0 = calendar.startOfDay(for: snoozeDate)
            if snooze0 > today0 { return false }
        }

        return today0 >= scheduled0
    }

    /// Performs the rollover: updates the active start date + clears the scheduled date.
    static func confirmStartNewMeso(on date: Date = Date()) {
        let d0 = calendar.startOfDay(for: date)
        setActiveStartDate(d0)
        clearScheduledNextMeso()
    }

    static func delayScheduledStart(byDays days: Int = 1) {
        guard let scheduled = scheduledStartDate else { return }
        let scheduled0 = calendar.startOfDay(for: scheduled)
        let newDate = calendar.date(byAdding: .day, value: max(1, days), to: scheduled0) ?? scheduled0
        scheduleNextMeso(on: newDate)
    }

    /// Optional: "Not now" for today only (prompt again tomorrow)
    static func snoozePromptUntilTomorrow() {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) ?? Date()
        UserDefaults.standard.set(tomorrow.timeIntervalSince1970, forKey: promptSnoozeEpochKey)
    }
}


/// The rollover sheet's four actions. Each writes through `AppStateBridge` (AppState is the authority; the bridge mirrors to
/// UserDefaults), so what the lifter chose survives a relaunch's `restoreUserDefaultsFromAppStateIfAvailable`.
enum MesoRolloverActions {
    /// Moves the scheduled start `days` later (as `MesoLifecycle.delayScheduledStart`), clearing the snooze.
    static func delay(byDays days: Int, in context: ModelContext) {
        guard let scheduled = MesoLifecycle.scheduledStartDate else { return }
        let cal = Calendar.current
        let start = cal.startOfDay(for: scheduled)
        reschedule(to: cal.date(byAdding: .day, value: max(1, days), to: start) ?? start, in: context)
    }

    static func reschedule(to date: Date, in context: ModelContext) {
        AppStateBridge.setScheduledNextMesoStartDate(date, in: context)
        AppStateBridge.setMesoPromptSnoozeUntil(nil, in: context)
    }

    /// "Not now": the prompt is held until tomorrow.
    static func snoozeUntilTomorrow(in context: ModelContext) {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date())) ?? Date()
        AppStateBridge.setMesoPromptSnoozeUntil(tomorrow, in: context)
    }

    static func startToday(_ date: Date = Date(), in context: ModelContext) {
        MesoLifecycle.confirmStartNewMeso(on: date)
        AppStateBridge.setActiveMesoStartDate(date, in: context)   // also clears the scheduled start and snooze in AppState
    }
}

/// App-layer seam between program seeding (Domain) and the meso lifecycle (App).
///
/// The Domain seeders deliberately know nothing about MesoLifecycle — they only
/// write SwiftData. Something still has to move the lifecycle's active start date
/// when a new regular meso is seeded. Both maintenance seeding sites already do
/// this at their call site; this type is the same step for the two
/// hypertrophy-seeding sites, in one place instead of two.
enum MesoSeedingCoordinator {

    /// Seeds the program described by `result`, then anchors meso labeling to
    /// the day the seeder actually used.
    ///
    /// The start day is resolved through the seeder's own
    /// `effectiveStartDay(for:)` rather than re-derived here, so the anchor can
    /// never disagree with the block's real start — including when a past date
    /// is clamped forward to today.
    @discardableResult
    static func applyOnboardingResult(
        _ result: OnboardingResult,
        context: ModelContext,
        overrides: PreviewOverrides? = nil
    ) -> Result<Void, ProgramApplicationService.ApplyError> {
        let startDay = DUPProgramReplaceService.effectiveStartDay(for: result.startDate)

        let outcome = ProgramApplicationService.apply(
            result,
            context: context,
            startDate: startDay,
            overrides: overrides
        )
        // A failed seed leaves the lifecycle anchor where it was.
        guard case .success = outcome else { return outcome }

        MesoLifecycle.confirmStartNewMeso(on: startDay)
        // Mirror the anchor into the syncable AppState, matching what both
        // maintenance seeding sites do. Without this, ContentView's launch-time
        // restoreUserDefaultsFromAppStateIfAvailable writes the stale AppState
        // value back over the anchor we just set.
        AppStateBridge.setActiveMesoStartDate(startDay, in: context)
        return outcome
    }
}
