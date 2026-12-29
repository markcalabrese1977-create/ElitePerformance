import Foundation
import SwiftData

/// Backfill logging: a backfill reports what it did through `note` (as many times as it likes while it works); the startup
/// runner turns those notes into EXACTLY ONE log line per backfill: "<TypeName>: <result>", where the result is "not needed"
/// or what it changed. A backfill run on its own (a test) just prints its notes.
enum BackfillLog {
    /// Notes collected for the backfill that is currently running; nil outside `StartupBackfills.run`.
    static var collector: [String]?
    /// Every line `StartupBackfills.run` emits, for tests.
    static var lineSink: ((String) -> Void)?

    static func note(_ message: String) {
        if collector != nil { collector?.append(message) } else { print("\(message)") }
    }

    /// "ℹ️ Foo backfill not needed." / "✅ Foo completed. Updated 3 items." -> a result without the emoji and trailing period.
    static func result(from notes: [String]) -> String {
        guard !notes.isEmpty else { return "ran (no output)" }
        if notes.contains(where: { $0.contains("not needed") }) { return "not needed" }
        return notes.map { n -> String in
            var t = n
            for prefix in ["ℹ️ ", "✅ ", "⚠️ "] where t.hasPrefix(prefix) { t.removeFirst(prefix.count) }
            while t.hasSuffix(".") { t.removeLast() }
            return t
        }.joined(separator: "; ")
    }
}

/// For a repair that no current code path creates work for (only data from an older build or an imported backup needs it):
/// once it has run and found nothing to change, later launches of the same build leave it out. Device state, not data: the
/// keys end ".completed", so every restore and import clears them, and each holds the build, so a new build runs it again.
struct BackfillCleanFlags {
    var defaults: UserDefaults = .standard
    var build: String = "\(BuildInfo.version) (\(BuildInfo.build)) \(BuildInfo.commit)"

    var loadEverWritten: String? {
        get { defaults.string(forKey: "backfill.loadEverWritten.completed") }
        nonmutating set { defaults.set(newValue, forKey: "backfill.loadEverWritten.completed") }
    }
    var syncFields: String? {
        get { defaults.string(forKey: "backfill.syncFields.completed") }
        nonmutating set { defaults.set(newValue, forKey: "backfill.syncFields.completed") }
    }

    /// Runs `repair` unless this build has already found nothing for it to do. `repair` answers true only when it read the
    /// store and changed nothing: a run that repaired something, or could not read, is run again next time.
    func runUnlessClean(_ flag: WritableKeyPath<BackfillCleanFlags, String?>, _ repair: () -> Bool) {
        var copy = self
        guard copy[keyPath: flag] != build else {
            BackfillLog.note("ℹ️ not run: nothing to repair on an earlier launch of this build.")
            return
        }
        if repair() { copy[keyPath: flag] = build }
    }
}
