import Foundation
import SwiftData
import Combine
import UIKit
import SQLite3

// MARK: - Destination

/// Where automatic backups are written. iCloud Drive (the app's ubiquity container) is off-device; the fallback is a local folder.
enum AutoBackupDestination: Equatable {
    case iCloud(URL)
    case local(URL)

    var directory: URL { switch self { case .iCloud(let u), .local(let u): return u } }
    var isOffDevice: Bool { if case .iCloud = self { return true } else { return false } }

    static let containerIdentifier = "iCloud.com.markcalabrese.ElitePerformance"

    /// Looks up the ubiquity container (this can block; call it OFF the main thread). Without iCloud (signed out, disabled,
    /// no network identity) it falls back to Application Support/AutoBackups and says so: not off-device.
    static func resolve() -> AutoBackupDestination {
        if let container = FileManager.default.url(forUbiquityContainerIdentifier: containerIdentifier) {
            return .iCloud(container.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent("Backups", isDirectory: true))
        }
        return .local(localFallbackDirectory())
    }

    /// Why iCloud is (not) usable, for the Settings status line and the Today banner.
    enum ICloudAvailability: Equatable {
        case available
        /// No iCloud account is signed in on this device.
        case noAccount
        /// An account exists but iCloud Drive is off for this app (or the container is unavailable).
        case driveOffForApp

        var explanation: String? {
            switch self {
            case .available: return nil
            case .noAccount: return "No iCloud account is signed in on this device."
            case .driveOffForApp: return "iCloud Drive is turned off for Elite Performance (Settings → your name → iCloud → Drive)."
            }
        }
    }

    /// Pure: the reason for the two inputs the system gives (the identity token says whether an account is signed in).
    static func availability(hasAccount: Bool, containerAvailable: Bool) -> ICloudAvailability {
        if containerAvailable { return .available }
        return hasAccount ? .driveOffForApp : .noAccount
    }

    /// Blocking; call OFF the main thread.
    static func currentAvailability() -> ICloudAvailability {
        availability(hasAccount: FileManager.default.ubiquityIdentityToken != nil,
                     containerAvailable: FileManager.default.url(forUbiquityContainerIdentifier: containerIdentifier) != nil)
    }

    static func localFallbackDirectory() -> URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AutoBackups", isDirectory: true)
    }
}

struct AutoBackupFile: Equatable, Identifiable {
    let url: URL
    let date: Date
    var id: URL { url }
}

enum AutoBackupError: LocalizedError {
    case emptyStore
    case verifyFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyStore: return "There is nothing to back up yet."
        case .verifyFailed(let m): return "The backup did not verify (\(m)); the previous backup was kept."
        }
    }
}

// MARK: - Engine (synchronous, no UI, testable)

enum AutoBackupEngine {
    /// A file-name prefix, not a defaults key (a computed property so the persisted-key scan does not mistake it for one).
    static var prefix: String { "ElitePerformance_AutoBackup_" }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss-SSS'Z'"
        return f
    }()

    static func fileName(for date: Date) -> String { prefix + stamp.string(from: date) + ".json" }

    /// How long, and how many, guard backups (reason `beforeMesoSeed`, taken by SeedBackupGuard before a new block is seeded) are
    /// protected from pruning. 14 days covers a full rotation of the program plus a week, so the data from before a seed is
    /// still there when its result has been lived with; 10 bounds the storage a burst of seeds can pin.
    static let guardBackupProtectionDays = 14
    static let guardBackupProtectionCount = 10

    /// The time in a backup's file name, nil when the name is not one of ours.
    static func date(fromFileName name: String) -> Date? {
        guard name.hasPrefix(prefix), name.hasSuffix(".json") else { return nil }
        return stamp.date(from: String(name.dropFirst(prefix.count).dropLast(5)))
    }

    /// The recorded guard backups still worth protecting at `now`, newest first: under 14 days old by the time in the file name,
    /// the newest 10, and whose file still exists. Anything else is dropped from the record.
    static func retainedGuardBackups(_ recorded: [String], now: Date, fileExists: (String) -> Bool) -> [String] {
        let limit = TimeInterval(guardBackupProtectionDays) * 86_400
        let dated = Set(recorded).compactMap { name -> (String, Date)? in
            guard let d = date(fromFileName: name), now.timeIntervalSince(d) < limit, fileExists(name) else { return nil }
            return (name, d)
        }
        return dated.sorted { $0.1 > $1.1 }.prefix(guardBackupProtectionCount).map(\.0)
    }

    /// Newest first. Only files this service wrote (by name) are listed, and so ever pruned.
    static func list(in directory: URL) -> [AutoBackupFile] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { u -> AutoBackupFile? in
            let n = u.lastPathComponent
            guard n.hasPrefix(prefix), n.hasSuffix(".json") else { return nil }
            guard let d = stamp.date(from: String(n.dropFirst(prefix.count).dropLast(5))) else { return nil }
            return AutoBackupFile(url: u, date: d)
        }.sorted { $0.date > $1.date }
    }

    /// Every automatic backup found in the (iCloud) primary folder AND the local folder, whoever wrote them, newest first.
    /// The same file name in both is one backup (the primary copy is kept).
    static func listAll(primary: URL, local: URL) -> [AutoBackupFile] {
        var files = list(in: primary)
        if local != primary {
            let have = Set(files.map { $0.url.lastPathComponent })
            files += list(in: local).filter { !have.contains($0.url.lastPathComponent) }
        }
        return files.sorted { $0.date > $1.date }
    }

    /// Verify-then-move. `temp` is an export written to a temporary file; it is decoded and its counts (sessions, history,
    /// custom exercises, mesos) compared with `live`. Only then is it placed (copied with file coordination into `directory`
    /// under a NEW name, so an existing backup is never overwritten) and the placed copy verified again. Any failure removes
    /// what this call wrote and throws: a failed verify can never replace or damage a good backup.
    static func place(temp: URL, live: BackupContentSummary, into directory: URL, now: Date, coordinated: Bool) throws -> AutoBackupFile {
        let fm = FileManager.default
        let tempSummary: BackupContentSummary
        do { tempSummary = try BackupContentSummary.of(file: temp) } catch { throw AutoBackupError.verifyFailed("unreadable: \(error.localizedDescription)") }
        guard tempSummary.verifiedCounts == live.verifiedCounts else {
            throw AutoBackupError.verifyFailed("counts differ from your data: \(tempSummary.verifiedCounts) vs \(live.verifiedCounts)")
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // A NEW name, always: a backup that already holds this name (same millisecond) is never overwritten or removed; the next free millisecond is used.
        var stampDate = now
        while fm.fileExists(atPath: directory.appendingPathComponent(fileName(for: stampDate)).path) { stampDate = stampDate.addingTimeInterval(0.001) }
        let dest = directory.appendingPathComponent(fileName(for: stampDate))
        do {
            if coordinated {
                var coordinationError: NSError?
                var copyError: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: dest, options: .forReplacing, error: &coordinationError) { url in
                    do {
                        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                        try fm.copyItem(at: temp, to: url)
                    } catch { copyError = error }
                }
                if let e = coordinationError ?? copyError { throw e }
            } else {
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: temp, to: dest)
            }
            let placed = try BackupContentSummary.of(file: dest)
            guard placed.verifiedCounts == live.verifiedCounts else { throw AutoBackupError.verifyFailed("the copy in place differs") }
        } catch {
            try? fm.removeItem(at: dest)
            if let e = error as? AutoBackupError { throw e }
            throw AutoBackupError.verifyFailed(error.localizedDescription)
        }
        return AutoBackupFile(url: dest, date: stampDate)
    }

    // MARK: Retention

    /// The dates to keep: the newest backup always, the newest of each of the 7 most recent days, 8 most recent weeks and
    /// 12 most recent months that have one.
    static func keepSet(_ dates: [Date], calendar: Calendar = Calendar(identifier: .gregorian)) -> Set<Date> {
        let sorted = dates.sorted(by: >)
        guard let newest = sorted.first else { return [] }
        var keep: Set<Date> = [newest]
        func newestPerBucket(_ key: (Date) -> DateComponents, limit: Int) {
            var seen: [DateComponents] = []
            for d in sorted {
                let k = key(d)
                if seen.contains(k) { continue }
                if seen.count == limit { break }
                seen.append(k); keep.insert(d)
            }
        }
        newestPerBucket({ calendar.dateComponents([.year, .month, .day], from: $0) }, limit: 7)
        newestPerBucket({ calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: $0) }, limit: 8)
        newestPerBucket({ calendar.dateComponents([.year, .month], from: $0) }, limit: 12)
        return keep
    }

    /// Completed sessions in a backup file, nil when it cannot be decoded.
    static let decodeCompletedSessions: (AutoBackupFile) -> Int? = { try? BackupContentSummary.of(file: $0.url).completedSessions }

    /// Prunes by the retention rules, with one more guard: a backup holding MORE completed sessions than the newest verified
    /// backup is never pruned. If the data shrinks (something went wrong and the newest backups are smaller), the last backups
    /// that still hold the larger history must survive the rotation. "Newest verified" = the newest file that decodes.
    @discardableResult
    static func prune(in directory: URL, calendar: Calendar = Calendar(identifier: .gregorian), protecting: Set<String> = [],
                      completedSessions: (AutoBackupFile) -> Int? = decodeCompletedSessions) -> [AutoBackupFile] {
        let files = list(in: directory)
        let keep = keepSet(files.map(\.date), calendar: calendar)
        // `protecting`: the build-change backup (the data as it was before an upgrade's backfills) is never rotated away by a
        // later backup the same day.
        let candidates = files.filter { !keep.contains($0.date) && !protecting.contains($0.url.lastPathComponent) }
        guard !candidates.isEmpty else { return [] }
        var newestVerified: Int?                                  // files are newest first
        for f in files { if let n = completedSessions(f) { newestVerified = n; break } }
        var removed: [AutoBackupFile] = []
        for f in candidates {
            if let newest = newestVerified, let n = completedSessions(f), n > newest { continue }
            if (try? FileManager.default.removeItem(at: f.url)) != nil { removed.append(f) }
        }
        return removed
    }
}

// MARK: - Store snapshot

/// A copy of the store as it stands at one instant, taken with SQLite's own backup call while the app goes on writing.
/// The export reads the COPY: reading the live store off the main thread crashes the app ("model instance was invalidated")
/// when something on the main thread deletes a row the export has not read yet.
nonisolated enum StoreSnapshot {
    struct Failed: LocalizedError {
        let code: Int32
        var errorDescription: String? { "The data could not be copied for the backup (SQLite \(code))." }
    }

    static func copy(_ source: URL, to destination: URL) throws {
        var from: OpaquePointer?, to: OpaquePointer?
        defer { sqlite3_close(from); sqlite3_close(to) }
        var code = sqlite3_open_v2(source.path, &from, SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK else { throw Failed(code: code) }
        code = sqlite3_open_v2(destination.path, &to, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK else { throw Failed(code: code) }
        sqlite3_busy_timeout(from, 2000)
        guard let backup = sqlite3_backup_init(to, "main", from, "main") else { throw Failed(code: sqlite3_errcode(to)) }
        var tries = 0
        repeat {
            code = sqlite3_backup_step(backup, -1)                  // every page in one step: one consistent state
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { sqlite3_sleep(50); tries += 1 }
        } while (code == SQLITE_BUSY || code == SQLITE_LOCKED) && tries < 100
        let finished = sqlite3_backup_finish(backup)
        guard code == SQLITE_DONE, finished == SQLITE_OK else { throw Failed(code: code == SQLITE_DONE ? finished : code) }
    }
}

// MARK: - Device state (not part of a backup)

/// Status of automatic backups. This is DEVICE state: it describes this device's backup history, so it is registered in
/// PersistedKeyRegistry and excluded from a restore (restoring an old backup must not claim "backed up just now").
struct AutoBackupStatusStore {
    var defaults: UserDefaults = .standard

    var lastSuccess: Date? {
        get { (defaults.object(forKey: "autoBackup.lastSuccess") as? Double).map { Date(timeIntervalSince1970: $0) } }
        nonmutating set { defaults.set(newValue?.timeIntervalSince1970, forKey: "autoBackup.lastSuccess") }
    }
    /// The last success that reached iCloud (the banner is about this one).
    var lastOffDeviceSuccess: Date? {
        get { (defaults.object(forKey: "autoBackup.lastOffDeviceSuccess") as? Double).map { Date(timeIntervalSince1970: $0) } }
        nonmutating set { defaults.set(newValue?.timeIntervalSince1970, forKey: "autoBackup.lastOffDeviceSuccess") }
    }
    var lastWasOffDevice: Bool {
        get { defaults.bool(forKey: "autoBackup.lastWasOffDevice") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.lastWasOffDevice") }
    }
    var lastVerified: Bool {
        get { defaults.bool(forKey: "autoBackup.lastVerified") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.lastVerified") }
    }
    var lastLaunchCommit: String? {
        get { defaults.string(forKey: "autoBackup.lastLaunchCommit") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.lastLaunchCommit") }
    }
    var lastForegroundDay: String? {
        get { defaults.string(forKey: "autoBackup.lastForegroundDay") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.lastForegroundDay") }
    }
    /// Daily backups that failed one after another, and when the last one did (see `foregrounded`). A success clears both.
    var dailyFailures: Int {
        get { defaults.integer(forKey: "autoBackup.dailyFailures") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.dailyFailures") }
    }
    var lastDailyFailure: Date? {
        get { (defaults.object(forKey: "autoBackup.lastDailyFailure") as? Double).map { Date(timeIntervalSince1970: $0) } }
        nonmutating set { defaults.set(newValue?.timeIntervalSince1970, forKey: "autoBackup.lastDailyFailure") }
    }
    /// The lifter chose "Use local backups only" while iCloud was unavailable: the Today banner stays away until a backup
    /// reaches iCloud again (which clears this).
    var localOnly: Bool {
        get { defaults.bool(forKey: "autoBackup.localOnly") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.localOnly") }
    }
    /// File name of the newest build-change backup (the pre-upgrade snapshot): pruning keeps it.
    var lastBuildChangeBackup: String? {
        get { defaults.string(forKey: "autoBackup.lastBuildChangeBackup") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.lastBuildChangeBackup") }
    }
    /// File names of the backups SeedBackupGuard took (reason `beforeMesoSeed`), newest first; pruning keeps the recent ones.
    var guardBackups: [String] {
        get { defaults.stringArray(forKey: "autoBackup.guardBackups") ?? [] }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.guardBackups") }
    }
    var bannerDismissedDay: String? {
        get { defaults.string(forKey: "autoBackup.bannerDismissedDay") }
        nonmutating set { defaults.set(newValue, forKey: "autoBackup.bannerDismissedDay") }
    }

    static func dayString(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    func recordSuccess(at date: Date, offDevice: Bool) {
        lastSuccess = date
        lastWasOffDevice = offDevice
        lastVerified = true
        dailyFailures = 0
        lastDailyFailure = nil
        if offDevice { lastOffDeviceSuccess = date; localOnly = false }
    }

    /// FF: no verified off-device backup for 7 days (or ever), and not dismissed today.
    func shouldShowBanner(now: Date, hasData: Bool, calendar: Calendar = .current) -> Bool {
        guard hasData else { return false }
        if localOnly { return false }
        if bannerDismissedDay == Self.dayString(now, calendar: calendar) { return false }
        guard let last = lastOffDeviceSuccess else { return true }
        return now.timeIntervalSince(last) > 7 * 86_400
    }
    func dismissBannerForToday(now: Date, calendar: Calendar = .current) { bannerDismissedDay = Self.dayString(now, calendar: calendar) }
}

// MARK: - Verify (Settings → Verify latest backup)

struct AutoBackupVerification: Equatable {
    let file: String
    let backup: [Int]
    let live: [Int]
    var matches: Bool { backup == live }
    var summary: String {
        func f(_ c: [Int]) -> String { "\(c[0]) sessions · \(c[1]) history · \(c[2]) custom exercises · \(c[3]) blocks" }
        return matches ? "Verified: \(f(backup))" : "Does not match. Backup: \(f(backup)). This device: \(f(live))."
    }

    /// Decodes `file` into a SCRATCH in-memory container through the real importer (without the device side effects) and
    /// compares what ended up in it with the live store.
    static func verify(file: URL, against live: ModelContext) throws -> AutoBackupVerification {
        let scratch = try ModelContainer(
            for: AppSchema.makeSchema(),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        try BackupSnapshotImporter.importFullBackupJSON(from: file, modelContainer: scratch, applyingDeviceSideEffects: false)
        return AutoBackupVerification(
            file: file.lastPathComponent,
            backup: try BackupContentSummary.of(store: ModelContext(scratch)).verifiedCounts,
            live: try BackupContentSummary.of(store: live).verifiedCounts)
    }
}

// MARK: - Service

@MainActor
final class AutoBackupService: ObservableObject {
    static let shared = AutoBackupService()

    enum Reason: String { case sessionCompleted, buildChanged, daily, manual, beforeMesoSeed }

    @Published private(set) var statusRevision = 0
    @Published private(set) var lastError: String?
    @Published private(set) var isRunning = false
    /// Why backups are not reaching iCloud (updated every time a backup is placed locally).
    @Published private(set) var iCloudAvailability: AutoBackupDestination.ICloudAvailability = .available

    let status: AutoBackupStatusStore
    private let resolveDestination: @Sendable () -> AutoBackupDestination
    private let checkAvailability: @Sendable () -> AutoBackupDestination.ICloudAvailability
    private let localBackupsDirectory: URL
    private let now: () -> Date
    private let currentCommit: () -> String
    private let calendar: Calendar
    private let log: (String) -> Void
    /// Asks iOS for time to finish a backup if the app leaves the foreground; returns the call that gives the time back.
    private let beginBackgroundTime: () -> () -> Void
    /// Makes the export. Always called off the main thread.
    private let exporter: @Sendable (ModelContainer) throws -> Pending

    init(status: AutoBackupStatusStore = AutoBackupStatusStore(),
         resolveDestination: @escaping @Sendable () -> AutoBackupDestination = { AutoBackupDestination.resolve() },
         checkAvailability: @escaping @Sendable () -> AutoBackupDestination.ICloudAvailability = { AutoBackupDestination.currentAvailability() },
         localBackupsDirectory: URL = AutoBackupDestination.localFallbackDirectory(),
         now: @escaping () -> Date = { Date() },
         currentCommit: @escaping () -> String = { BuildInfo.commit },
         calendar: Calendar = .current,
         log: @escaping (String) -> Void = { print($0) },
         beginBackgroundTime: (() -> () -> Void)? = nil,
         exporter: @escaping @Sendable (ModelContainer) throws -> Pending = { try AutoBackupService.makeExport(container: $0) }) {
        self.exporter = exporter
        self.beginBackgroundTime = beginBackgroundTime ?? { AutoBackupService.systemBackgroundTime() }
        self.log = log
        self.status = status
        self.resolveDestination = resolveDestination
        self.checkAvailability = checkAvailability
        self.localBackupsDirectory = localBackupsDirectory
        self.now = now
        self.currentCommit = currentCommit
        self.calendar = calendar
    }

    /// Looks up whether iCloud is usable (off the main thread) and publishes why not. Called when Settings or the Today banner
    /// appears, so the reason and "Use local backups only" show on a fresh launch, before any backup has been placed.
    func refreshICloudAvailability() async {
        let check = checkAvailability
        let latest = await Task.detached(priority: .utility) { check() }.value
        if latest != iCloudAvailability { iCloudAvailability = latest }
        // iCloud is back: the "local only" choice has done its job.
        if latest == .available, status.localOnly { status.localOnly = false; statusRevision += 1 }
    }

    // Triggers ---------------------------------------------------------------

    /// (1) A session was marked completed. Returns at once: the export, too, is made off the main thread.
    func sessionCompleted(container: ModelContainer) {
        guard !skipsEmptyStore(container, reason: .sessionCompleted) else { return }
        let end = beginBackgroundTime()                  // asked for here, while the app is certainly still in front
        Task { @MainActor in
            defer { end() }
            do { _ = try await backUp(container: container, reason: .sessionCompleted, launchCommit: nil) }
            catch { lastError = error.localizedDescription }
        }
    }

    /// (2) Launch of a build whose commit differs from the last launch's. Called by `StartupGate` after the interrupted-import
    /// check and BEFORE the backfills, and the backfills wait for it: the data is exported, then verified and placed, and only
    /// then do the backfills touch the store. `.success(nil)` = no backup was needed (same build, or an empty store).
    /// A failure is returned so the gate can hold the backfills.
    func backUpIfBuildChanged(container: ModelContainer) async -> Result<AutoBackupFile?, Error> {
        let commit = currentCommit()
        guard status.lastLaunchCommit != commit else {
            log("ℹ️ AutoBackup [buildChanged] not needed: this build (\(commit)) is the one of the last launch")
            return .success(nil)
        }
        let end = beginBackgroundTime()
        defer { end() }
        do { return .success(try await backUp(container: container, reason: .buildChanged, launchCommit: commit)) }
        catch AutoBackupError.emptyStore { return .success(nil) }
        catch { lastError = error.localizedDescription; return .failure(error) }
    }

    /// The lifter chose to go on after a failed build-change backup: record the build so the prompt does not repeat.
    func recordLaunchWithoutBackup() { status.lastLaunchCommit = currentCommit() }

    /// (3) The app came to the foreground: back up if the last success is more than 24h old, until one has succeeded that day.
    /// The day is marked only after the export has been written and verified in place, so one that fails, or is cut off with the
    /// app, is tried again at the next foreground. A failure that persists (two in a row) is tried at most once an hour.
    @discardableResult
    func foregrounded(container: ModelContainer) -> Bool {
        guard !isRunning, !dailyInFlight else { return false }       // one backup per launch: another is in flight
        let today = AutoBackupStatusStore.dayString(now(), calendar: calendar)
        guard status.lastForegroundDay != today else { return false }
        if let last = status.lastSuccess, now().timeIntervalSince(last) <= 24 * 3600 { return false }
        if status.dailyFailures >= 2, let last = status.lastDailyFailure, (0..<3600).contains(now().timeIntervalSince(last)) { return false }
        guard !skipsEmptyStore(container, reason: .daily) else { return false }
        dailyInFlight = true                   // set here: `isRunning` turns true only once the task below has started
        let end = beginBackgroundTime()
        Task { @MainActor in
            defer { dailyInFlight = false; end() }
            do {
                _ = try await backUp(container: container, reason: .daily, launchCommit: nil)
                status.lastForegroundDay = today
            } catch {
                lastError = error.localizedDescription
                status.dailyFailures += 1
                status.lastDailyFailure = now()
            }
        }
        return true
    }

    private var dailyInFlight = false

    /// Settings → Back up now.
    func backUpNow(container: ModelContainer) async -> Result<AutoBackupFile, Error> {
        let end = beginBackgroundTime()
        defer { end() }
        do { return .success(try await backUp(container: container, reason: .manual, launchCommit: nil)) }
        catch { lastError = error.localizedDescription; return .failure(error) }
    }

    /// Before any next-meso, new-program or maintenance seeding writes: export, verify and place a backup, and only then say
    /// go. `.success(nil)` = the store is empty, so there is nothing to protect (a first run). A failure blocks the seed.
    func backUpBeforeMesoSeed(container: ModelContainer) async -> Result<AutoBackupFile?, Error> {
        let end = beginBackgroundTime()
        defer { end() }
        do { return .success(try await backUp(container: container, reason: .beforeMesoSeed, launchCommit: nil)) }
        catch AutoBackupError.emptyStore { return .success(nil) }
        catch { lastError = error.localizedDescription; return .failure(error) }
    }

    // Pipeline ---------------------------------------------------------------

    /// `directory` is the directory this export was made in (removed as a whole when the backup is done); nil for a caller that supplies its own file.
    nonisolated struct Pending { let temp: URL; let live: BackupContentSummary; var directory: URL? = nil }

    /// Export the store to a temp file and note its counts, both from ONE context: a context on a snapshot copy of the store
    /// (`StoreSnapshot`), so nothing the app does meanwhile can change or remove what is being read. An internal export: its
    /// own directory and a timestamp + UUID name, so it can never share a path with another backup, a snapshot, a digest or
    /// the user's own Export. The service's own triggers call it off the main thread (`backUp`).
    nonisolated static func makeExport(container: ModelContainer) throws -> Pending {
        guard let store = container.configurations.first(where: { !$0.isStoredInMemoryOnly })?.url else {
            return try makeExport(reading: ModelContext(container))          // no file to copy (a store in memory)
        }
        // Named like an automatic export's folder and files, so a launch after a cut-off run clears it (`removeLeftoverExports`).
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ep_auto_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("ElitePerformance_Backup_v1_snapshot.store")
        try StoreSnapshot.copy(store, to: copy)
        return try autoreleasepool {
            let schema = AppSchema.makeSchema()
            let snapshot = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: copy, cloudKitDatabase: .none))
            return try makeExport(reading: ModelContext(snapshot))
        }
    }

    nonisolated private static func makeExport(reading ctx: ModelContext) throws -> Pending {
        let live = try BackupContentSummary.of(store: ctx)
        if live.isEmpty { throw AutoBackupError.emptyStore }
        let export = try BackupSnapshotExporter.exportInternal(modelContext: ctx, purpose: "auto")
        return Pending(temp: export.url, live: live, directory: export.directory)
    }

    func export(container: ModelContainer) throws -> Pending { try Self.makeExport(container: container) }

    /// An empty store has nothing to back up. Asked before any background work is started, with counts only (cheap).
    private func skipsEmptyStore(_ container: ModelContainer, reason: Reason) -> Bool {
        let ctx = ModelContext(container)
        guard let sessions = try? ctx.fetchCount(FetchDescriptor<Session>()),
              let history = try? ctx.fetchCount(FetchDescriptor<SessionHistory>()),
              let customs = try? ctx.fetchCount(FetchDescriptor<CustomExercise>()),
              let blocks = try? ctx.fetchCount(FetchDescriptor<MesoBlock>()),
              sessions + history + customs + blocks == 0 else { return false }
        log("ℹ️ AutoBackup [\(reason.rawValue)] skipped: \(AutoBackupError.emptyStore.localizedDescription)")
        return true
    }

    /// The whole of one backup, in its turn: export off the main thread, then place. An export that could not be made is
    /// logged here; `place` logs its own outcome.
    private func backUp(container: ModelContainer, reason: Reason, launchCommit: String?) async throws -> AutoBackupFile {
        let exporter = exporter
        return try await inTurn {
            let pending: Pending
            do { pending = try await Task.detached(priority: .userInitiated) { try exporter(container) }.value }
            catch {
                self.log("ℹ️ AutoBackup [\(reason.rawValue)] skipped: \(error.localizedDescription)")
                throw error
            }
            return try await self.performPlace(pending, reason: reason, launchCommit: launchCommit)
        }
    }

    static func systemBackgroundTime() -> () -> Void {
        var id = UIBackgroundTaskIdentifier.invalid
        let end = {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask(withName: "AutoBackup") { MainActor.assumeIsolated { end() } }
        return end
    }

    /// The asynchronous half: look up the destination off the main thread, verify, place, prune, record. Logs exactly one line
    /// per attempt: trigger, destination (iCloud / local), verified or FAILED, and the counts.
    /// One backup at a time: a caller that arrives while another run is in flight waits for it to finish, then places its OWN export
    /// and returns its own file. Runs go in arrival order and never overlap.
    func place(_ pending: Pending, reason: Reason, launchCommit: String?) async throws -> AutoBackupFile {
        try await inTurn { try await self.performPlace(pending, reason: reason, launchCommit: launchCommit) }
    }

    private func inTurn(_ work: @escaping @MainActor () async throws -> AutoBackupFile) async throws -> AutoBackupFile {
        let previous = queueTail
        queued += 1
        isRunning = true                       // true from arrival until the last queued run is done (no gap between two runs)
        let run = Task { @MainActor () -> AutoBackupFile in
            _ = await previous?.value
            defer { queued -= 1; isRunning = queued > 0 }
            return try await work()
        }
        queueTail = Task { @MainActor in _ = await run.result }
        return try await run.value
    }

    private var queueTail: Task<Void, Never>?
    private var queued = 0

    private func performPlace(_ pending: Pending, reason: Reason, launchCommit: String?) async throws -> AutoBackupFile {
        defer { try? FileManager.default.removeItem(at: pending.directory ?? pending.temp) }   // what `export` created: its own directory
        let resolver = resolveDestination
        let availabilityCheck = checkAvailability
        let stamp = now()
        let protectedName = status.lastBuildChangeBackup
        let isBuildChange = reason == .buildChanged
        let recordedGuards = status.guardBackups
        let isGuard = reason == .beforeMesoSeed
        let localDirectory = localBackupsDirectory
        let outcome = await Task.detached(priority: .utility) { () -> (AutoBackupDestination, Result<AutoBackupFile, Error>, AutoBackupDestination.ICloudAvailability?, [String]) in
            let destination = resolver()
            let availability: AutoBackupDestination.ICloudAvailability? = destination.isOffDevice ? .available : availabilityCheck()
            do {
                let file = try AutoBackupEngine.place(temp: pending.temp, live: pending.live, into: destination.directory, now: stamp,
                                                      coordinated: destination.isOffDevice)
                // Guard backups: this one (when it is one) plus the recorded ones that are still recent, at most 10, and still on
                // disk (in this destination or the local folder, so a switch between iCloud and local does not forget them).
                let fm = FileManager.default
                let retained = AutoBackupEngine.retainedGuardBackups(recordedGuards + (isGuard ? [file.url.lastPathComponent] : []), now: stamp) { name in
                    fm.fileExists(atPath: destination.directory.appendingPathComponent(name).path)
                        || fm.fileExists(atPath: localDirectory.appendingPathComponent(name).path)
                }
                var keep = Set([protectedName].compactMap { $0 }).union(retained)
                if isBuildChange { keep.insert(file.url.lastPathComponent) }
                AutoBackupEngine.prune(in: destination.directory, protecting: keep)
                return (destination, .success(file), availability, retained)
            } catch { return (destination, .failure(error), availability, recordedGuards) }
        }.value
        let (destination, result, availability, retainedGuards) = outcome
        if let availability { iCloudAvailability = availability }
        let c = pending.live.verifiedCounts
        let counts = "sessions=\(c[0]) history=\(c[1]) custom=\(c[2]) blocks=\(c[3])"
        let where_ = destination.isOffDevice ? "iCloud" : "local"
        switch result {
        case .success(let file):
            log("ℹ️ AutoBackup [\(reason.rawValue)] \(where_) verified · \(counts) · \(file.url.lastPathComponent)")
            status.recordSuccess(at: stamp, offDevice: destination.isOffDevice)
            if isBuildChange { status.lastBuildChangeBackup = file.url.lastPathComponent }
            status.guardBackups = retainedGuards
            if let launchCommit { status.lastLaunchCommit = launchCommit }
            lastError = nil
            statusRevision += 1
            return file
        case .failure(let error):
            log("🛑 AutoBackup [\(reason.rawValue)] \(where_) FAILED (\(error.localizedDescription)) · \(counts)")
            throw error
        }
    }

    // Listing for Settings -----------------------------------------------------

    func availableBackups() async -> (files: [AutoBackupFile], destination: AutoBackupDestination) {
        let resolver = resolveDestination
        let localDirectory = localBackupsDirectory
        return await Task.detached(priority: .utility) {
            let d = resolver()
            return (AutoBackupEngine.listAll(primary: d.directory, local: localDirectory), d)
        }.value
    }
}

/// What the Settings Backup & Restore rows allow. Pure, so the rules are tested: Restore and Move data never depend on this
/// device's own data or on this device having written a backup; only the actions that need something to act on are gated.
struct BackupRowAvailability: Equatable {
    var restoreEnabled: Bool
    var importEnabled: Bool
    var exportEnabled: Bool
    var verifyEnabled: Bool

    static func of(backupCount: Int, storeHasData: Bool, busy: Bool) -> BackupRowAvailability {
        BackupRowAvailability(restoreEnabled: true,            // the screen opens and says what it found (or that nothing was)
                              importEnabled: true,             // always: the point of a new phone
                              exportEnabled: storeHasData,
                              verifyEnabled: !busy && backupCount > 0)
    }
}
