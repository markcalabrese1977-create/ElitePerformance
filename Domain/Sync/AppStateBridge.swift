import Foundation
import SwiftData

enum AppStateBridge {
    private static let activeStartEpochKey = "meso.activeStartDateEpoch"
    static let scheduledStartEpochKey = "meso.scheduledStartDateEpoch"
    private static let promptSnoozeEpochKey = "meso.promptSnoozeEpoch"
    private static let anchorDateKey = "meso.anchorDate"
    private static let anchorDayNumberKey = "meso.anchorDayNumber"
    /// The session screen's @AppStorage key for the warm-up card; AppState.warmupHidden is its backed-up copy.
    static let warmupHiddenKey = "warmup.isHidden.v1"


    static func shared(in context: ModelContext) -> AppState {
        let descriptor = FetchDescriptor<AppState>()
        if let existing = try? context.fetch(descriptor).first {
            return existing
        }

        let created = AppState()
        context.insert(created)
        try? context.save()
        return created
    }

    static func importFromUserDefaultsIfNeeded(in context: ModelContext) {
        let state = shared(in: context)
        var changed = false
        let now = Date()

        if state.activeMesoStartDate == nil {
            let t = UserDefaults.standard.double(forKey: activeStartEpochKey)
            if t > 0 {
                state.activeMesoStartDate = Date(timeIntervalSince1970: t)
                changed = true
            }
        }

        if state.scheduledNextMesoStartDate == nil {
            let t = UserDefaults.standard.double(forKey: scheduledStartEpochKey)
            if t > 0 {
                state.scheduledNextMesoStartDate = Date(timeIntervalSince1970: t)
                changed = true
            }
        }

        if state.mesoPromptSnoozeUntil == nil {
            let t = UserDefaults.standard.double(forKey: promptSnoozeEpochKey)
            if t > 0 {
                state.mesoPromptSnoozeUntil = Date(timeIntervalSince1970: t)
                changed = true
            }
        }

        if state.mesoAnchorDate == nil {
            let t = UserDefaults.standard.double(forKey: anchorDateKey)
            if t > 0 {
                state.mesoAnchorDate = Date(timeIntervalSince1970: t)
                changed = true
            }
        }

        if state.mesoAnchorDayNumber == nil {
            let v = UserDefaults.standard.integer(forKey: anchorDayNumberKey)
            if v > 0 {
                state.mesoAnchorDayNumber = v
                changed = true
            }
        }

        if state.warmupHidden == nil, let hidden = UserDefaults.standard.object(forKey: warmupHiddenKey) as? Bool {
            state.warmupHidden = hidden
            changed = true
        }

        if state.id == nil {
            state.id = UUID()
            changed = true
        }
        if state.createdAt == nil {
            state.createdAt = now
            changed = true
        }
        if changed {
            state.updatedAt = now
            try? context.save()
            print("✅ AppState imported from UserDefaults.")
        } else {
            print("ℹ️ AppState import not needed.")
        }
    }

    static func restoreUserDefaultsFromAppStateIfAvailable(in context: ModelContext) {
        let descriptor = FetchDescriptor<AppState>()
        guard let state = try? context.fetch(descriptor).first else {
            print("ℹ️ No AppState found to restore into UserDefaults.")
            return
        }

        syncToUserDefaults(from: state)
        print("✅ UserDefaults restored from AppState.")
    }

    static func syncToUserDefaults(from state: AppState) {
        if let d = state.activeMesoStartDate {
            UserDefaults.standard.set(d.timeIntervalSince1970, forKey: activeStartEpochKey)
        } else {
            UserDefaults.standard.removeObject(forKey: activeStartEpochKey)
        }

        if let d = state.scheduledNextMesoStartDate {
            UserDefaults.standard.set(d.timeIntervalSince1970, forKey: scheduledStartEpochKey)
        } else {
            UserDefaults.standard.removeObject(forKey: scheduledStartEpochKey)
        }

        if let d = state.mesoPromptSnoozeUntil {
            UserDefaults.standard.set(d.timeIntervalSince1970, forKey: promptSnoozeEpochKey)
        } else {
            UserDefaults.standard.removeObject(forKey: promptSnoozeEpochKey)
        }

        if let d = state.mesoAnchorDate {
            UserDefaults.standard.set(d.timeIntervalSince1970, forKey: anchorDateKey)
        } else {
            UserDefaults.standard.removeObject(forKey: anchorDateKey)
        }

        if let v = state.mesoAnchorDayNumber, v > 0 {
            UserDefaults.standard.set(v, forKey: anchorDayNumberKey)
        } else {
            UserDefaults.standard.removeObject(forKey: anchorDayNumberKey)
        }


        // Only ever written, never cleared: a nil AppState value means "not captured yet", and the device's own
        // setting must not be wiped by it.
        if let hidden = state.warmupHidden {
            UserDefaults.standard.set(hidden, forKey: warmupHiddenKey)
        }
    }


    static func setScheduledNextMesoStartDate(_ date: Date?, in context: ModelContext) {
        let state = shared(in: context)
        state.scheduledNextMesoStartDate = date.map { Calendar.current.startOfDay(for: $0) }
        state.updatedAt = Date()
        try? context.save()
        syncToUserDefaults(from: state)
    }

    /// Starting a block: sets the active start date and, by default, clears the scheduled next-meso date and the prompt snooze in
    /// AppState (the single authority), so a relaunch cannot restore a rollover prompt for a block that already started. Only the
    /// silent re-sync of the date (`MesoStartDateResync`) passes `clearingSchedule: false`: it starts nothing.
    static func setActiveMesoStartDate(_ date: Date?, clearingSchedule: Bool = true, in context: ModelContext) {
        let state = shared(in: context)
        state.activeMesoStartDate = date.map { Calendar.current.startOfDay(for: $0) }
        if clearingSchedule, date != nil {
            state.scheduledNextMesoStartDate = nil
            state.mesoPromptSnoozeUntil = nil
        }
        state.updatedAt = Date()
        try? context.save()
        syncToUserDefaults(from: state)
    }

    static func setMesoPromptSnoozeUntil(_ date: Date?, in context: ModelContext) {
        let state = shared(in: context)
        state.mesoPromptSnoozeUntil = date.map { Calendar.current.startOfDay(for: $0) }
        state.updatedAt = Date()
        try? context.save()
        syncToUserDefaults(from: state)
    }

    static func setMesoAnchor(date: Date?, dayNumber: Int?, in context: ModelContext) {
        let state = shared(in: context)
        state.mesoAnchorDate = date.map { Calendar.current.startOfDay(for: $0) }
        state.mesoAnchorDayNumber = dayNumber
        state.updatedAt = Date()
        try? context.save()
        syncToUserDefaults(from: state)
    }

    static func setWarmupHidden(_ hidden: Bool, in context: ModelContext) {
        let state = shared(in: context)
        guard state.warmupHidden != hidden else { return }
        state.warmupHidden = hidden
        state.updatedAt = Date()
        try? context.save()
    }
}
