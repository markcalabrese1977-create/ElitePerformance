import Foundation
import SwiftData
import Combine
import CryptoKit

/// What a backup (a file, or the live store) holds, for the import confirmation and for verifying a pre-import snapshot.
nonisolated struct BackupContentSummary: Equatable {
    var exportedAt: Date?
    var sessions: Int
    var completedSessions: Int
    /// The last session completed with at least one logged set (`Session.isPerformed`). `completedSessions` stays a count of what is stored:
    /// it is compared with the count kept by earlier versions (`DataSentinel`) to notice lost data.
    var lastCompletedDate: Date?
    var sessionHistory: Int
    var customExercises: Int
    var mesoBlocks: Int
    /// The id of the latest completed session (file: among those it holds; store: the latest on this device). nil when it has none or no id.
    var lastCompletedSessionId: UUID? = nil
    /// Ids of every completed session (a file's only; used to see whether the file contains this device's latest session).
    var completedSessionIds: Set<UUID> = []
    /// A file's build identity ("Backup from 1.2.2 (1) · abc1234"); nil for a store or a file from an older build.
    var buildIdentity: String? = nil
    /// The backup format version the file's writer used (nil = not stated).
    var fileSchemaVersion: Int? = nil

    /// Set when the file was written by a newer backup format than this app reads.
    var newerFormatWarning: String? {
        guard let v = fileSchemaVersion, v > BackupMetadataDTO.currentSchemaVersion else { return nil }
        return "This backup was made by a newer version of the app (backup format \(v); this app reads up to \(BackupMetadataDTO.currentSchemaVersion)). Some of its data may not be restored. Update the app first."
    }

    var isEmpty: Bool { sessions == 0 && sessionHistory == 0 && customExercises == 0 && mesoBlocks == 0 }

    /// The four counts a snapshot must reproduce exactly.
    var verifiedCounts: [Int] { [sessions, sessionHistory, customExercises, mesoBlocks] }

    static func of(file url: URL) throws -> BackupContentSummary {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snap = try decoder.decode(BackupSnapshotV1.self, from: Data(contentsOf: url))
        let completed = snap.sessions.filter { $0.statusRaw == SessionStatus.completed.rawValue }
        return BackupContentSummary(
            exportedAt: snap.exportedAt, sessions: snap.sessions.count, completedSessions: completed.count,
            lastCompletedDate: completed.filter { $0.isPerformed }.map(\.date).max(), sessionHistory: snap.sessionHistory.count,
            customExercises: snap.customExercises?.count ?? 0, mesoBlocks: snap.mesoBlocks.count,
            lastCompletedSessionId: completed.filter { $0.isPerformed }.max(by: { $0.date < $1.date })?.id,
            completedSessionIds: Set(completed.compactMap(\.id)),
            buildIdentity: snap.metadata?.summaryText,
            fileSchemaVersion: snap.metadata?.schemaVersion ?? (snap.version > 1 ? snap.version : nil))
    }

    static func of(store context: ModelContext) throws -> BackupContentSummary {
        let sessions = try context.fetch(FetchDescriptor<Session>())
        let completed = sessions.filter { $0.status == .completed }
        return BackupContentSummary(
            exportedAt: nil, sessions: sessions.count, completedSessions: completed.count,
            lastCompletedDate: completed.filter { $0.isPerformed }.map(\.date).max(),
            sessionHistory: try context.fetchCount(FetchDescriptor<SessionHistory>()),
            customExercises: try context.fetchCount(FetchDescriptor<CustomExercise>()),
            mesoBlocks: try context.fetchCount(FetchDescriptor<MesoBlock>()),
            lastCompletedSessionId: completed.filter { $0.isPerformed }.max(by: { $0.date < $1.date })?.id)
    }
}

extension SessionBackupDTO {
    /// The same test as `Session.isPerformed`, on a backup file's session.
    nonisolated var isPerformed: Bool { statusRaw == SessionStatus.completed.rawValue && items.contains { $0.actualReps.contains { $0 > 0 } } }
}

struct PreImportSnapshot: Equatable {
    let url: URL
    let date: Date
}

enum ImportSafetyError: LocalizedError {
    case snapshotFailed(String)
    case snapshotMismatch(String)

    var errorDescription: String? {
        switch self {
        case .snapshotFailed(let m): return "Import cancelled: could not save a copy of your current data first (\(m)). Nothing was changed."
        case .snapshotMismatch(let m): return "Import cancelled: the safety copy of your current data did not verify (\(m)). Nothing was changed."
        }
    }
}

/// Pre-import snapshots: Application Support/Backups/pre-import-<ISO timestamp>.json, the last 5 kept.
enum PreImportSnapshots {
    static let keepCount = 5
    static let undoWindowDays = 30

    static func defaultDirectory() -> URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Backups", isDirectory: true)
    }

    private static let stem = "pre-import-"

    private static func fileName(for date: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // ':' is not filename-safe everywhere
        return stem + f.string(from: date).replacingOccurrences(of: ":", with: "-") + ".json"
    }

    /// Exports the live store into `directory`, decodes it back and compares session / sessionHistory / customExercise /
    /// mesoBlock counts with the live store. Returns nil for an EMPTY store (nothing to protect; a snapshot of nothing would
    /// only evict a real one). Throws, leaving no file behind, when writing or verifying fails.
    @discardableResult
    static func take(from context: ModelContext, in directory: URL = defaultDirectory(), now: Date = Date()) throws -> PreImportSnapshot? {
        let live = try BackupContentSummary.of(store: context)
        if live.isEmpty { return nil }
        let fm = FileManager.default
        let dest = directory.appendingPathComponent(fileName(for: now))
        // Written under a temporary name, verified there, and only then renamed to its real name (one atomic rename on the same volume): a
        // kill at any earlier point leaves a `.partial` file that nothing lists, never a `pre-import-*.json` that is not whole and verified.
        let partial = directory.appendingPathComponent(fileName(for: now) + partialSuffix)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            removeStalePartials(in: directory)
            // An internal export: a directory and a name of its own (timestamp + UUID), removed as a whole afterwards. The old shared temp path
            // overwrote and then deleted a backup of the same per-second name.
            let export = try BackupSnapshotExporter.exportInternal(modelContext: context, purpose: "snapshot")
            defer { export.remove() }
            if fm.fileExists(atPath: partial.path) { try fm.removeItem(at: partial) }          // a stale .partial of this same snapshot name
            try fm.copyItem(at: export.url, to: partial)
        } catch {
            try? fm.removeItem(at: partial)
            throw ImportSafetyError.snapshotFailed(error.localizedDescription)
        }
        do {
            let written = try BackupContentSummary.of(file: partial)
            guard written.verifiedCounts == live.verifiedCounts else {
                throw ImportSafetyError.snapshotMismatch(
                    "sessions \(written.sessions)/\(live.sessions), history \(written.sessionHistory)/\(live.sessionHistory), custom exercises \(written.customExercises)/\(live.customExercises), blocks \(written.mesoBlocks)/\(live.mesoBlocks)")
            }
        } catch let e as ImportSafetyError {
            try? fm.removeItem(at: partial); throw e
        } catch {
            try? fm.removeItem(at: partial)
            throw ImportSafetyError.snapshotFailed("could not read it back: \(error.localizedDescription)")
        }
        do {
            // A snapshot of the same instant (same millisecond name) is replaced atomically, never deleted first.
            if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: partial) }
            else { try fm.moveItem(at: partial, to: dest) }
        } catch {
            try? fm.removeItem(at: partial)
            throw ImportSafetyError.snapshotFailed("could not put it in place: \(error.localizedDescription)")
        }
        prune(in: directory)
        return PreImportSnapshot(url: dest, date: now)
    }

    /// Suffix of a snapshot still being written. `list` only accepts `.json`, so a partial file is never a snapshot.
    static let partialSuffix = ".partial"

    static func removeStalePartials(in directory: URL) {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for u in urls where u.lastPathComponent.hasPrefix(stem) && u.lastPathComponent.hasSuffix(partialSuffix) { try? FileManager.default.removeItem(at: u) }
    }

    /// A cheap whole-file check: a JSON export ends with its closing brace, so a truncated copy (a kill during an older build's non-atomic copy)
    /// does not. Not a decode (a snapshot can be several MB and the restore screen asks on every redraw).
    static func looksComplete(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 2 else { return false }
        try? handle.seek(toOffset: size > 64 ? size - 64 : 0)
        guard let tail = try? handle.readToEnd(), let text = String(data: tail, encoding: .utf8) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("}")
    }

    /// Newest first.
    static func list(in directory: URL = defaultDirectory()) -> [PreImportSnapshot] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return urls.compactMap { u -> PreImportSnapshot? in
            let n = u.lastPathComponent
            guard n.hasPrefix(stem), n.hasSuffix(".json") else { return nil }
            var stamp = String(n.dropFirst(stem.count).dropLast(5))
            // restore the time colons: ...THH-mm-ss.SSSZ -> ...THH:mm:ss.SSSZ
            if let t = stamp.firstIndex(of: "T") {
                let head = stamp[..<t], tail = stamp[t...].replacingOccurrences(of: "-", with: ":")
                stamp = String(head) + tail
            }
            guard let d = f.date(from: stamp) else { return nil }
            return PreImportSnapshot(url: u, date: d)
        }.sorted { $0.date > $1.date }
    }

    static func prune(in directory: URL = defaultDirectory(), keeping: Int = keepCount) {
        for old in list(in: directory).dropFirst(keeping) { try? FileManager.default.removeItem(at: old.url) }
    }

    /// The snapshot "Restore pre-import state" offers: the newest one, while it is under 30 days old.
    static func undoCandidate(in directory: URL = defaultDirectory(), now: Date = Date()) -> PreImportSnapshot? {
        // The newest snapshot that is whole (a truncated or partial file is skipped, never offered).
        guard let s = list(in: directory).first(where: { looksComplete($0.url) }),
              now.timeIntervalSince(s.date) < Double(undoWindowDays) * 86_400 else { return nil }
        return s
    }
}

/// Written before an import wipes the store, deleted only once the import has fully succeeded (or was recovered in-process).
/// A marker found at launch means the app was killed mid-import.
struct InterruptedImportMarker: Codable, Equatable {
    var snapshotPath: String
    var startedAt: Date
    /// What the store holds once this import has committed (`RestoreFingerprint`): the backup file's SHA-256, its four counts, and a digest of the
    /// content a scratch import of it produces. nil in a marker written by an older build (or by a test importer): the launch then always asks.
    var expected: RestoreFingerprint.Expected? = nil

    static let fileName = "import-in-progress.json"

    private static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent(fileName) }

    static func write(snapshot: URL, startedAt: Date, expected: RestoreFingerprint.Expected? = nil, in directory: URL) throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try enc.encode(InterruptedImportMarker(snapshotPath: snapshot.path, startedAt: startedAt, expected: expected)).write(to: fileURL(in: directory), options: .atomic)
    }

    static func read(in directory: URL = PreImportSnapshots.defaultDirectory()) -> InterruptedImportMarker? {
        guard let data = try? Data(contentsOf: fileURL(in: directory)) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(InterruptedImportMarker.self, from: data)
    }

    static func exists(in directory: URL = PreImportSnapshots.defaultDirectory()) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(in: directory).path)
    }

    static func clear(in directory: URL = PreImportSnapshots.defaultDirectory()) {
        try? FileManager.default.removeItem(at: fileURL(in: directory))
    }

    /// The snapshot file: the recorded path, or (an app update can move the container) the same file name in `directory`.
    func resolvedSnapshotURL(in directory: URL) -> URL? {
        let recorded = URL(fileURLWithPath: snapshotPath)
        if FileManager.default.fileExists(atPath: recorded.path) { return recorded }
        let moved = directory.appendingPathComponent(recorded.lastPathComponent)
        return FileManager.default.fileExists(atPath: moved.path) ? moved : nil
    }
}

/// What a restore of a backup file must leave in the store, computed BEFORE the live store is touched, by importing the file into a scratch
/// in-memory store with the real importer. The digest is over the exported content with the volatile parts left out (export time and build
/// identity, and the `user` record: the importer overwrites it in place and a backup without one leaves the device's own), so a store that
/// holds exactly this data digests to the same value whichever way it got there.
enum RestoreFingerprint {
    struct Expected: Codable, Equatable {
        var fileSHA256: String
        var counts: [Int]
        var digest: String
    }

    static func sha256(of url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    static func digest(of context: ModelContext) throws -> String {
        let export = try BackupSnapshotExporter.exportInternal(modelContext: context, purpose: "digest")
        defer { export.remove() }
        guard var root = try JSONSerialization.jsonObject(with: Data(contentsOf: export.url)) as? [String: Any] else {
            throw ImportSafetyError.snapshotFailed("the export was not a JSON object")
        }
        for key in ["exportedAt", "metadata", "user"] { root.removeValue(forKey: key) }
        let canonical = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }

    /// Throws when the file cannot be imported or the import does not reproduce the file's own counts: the live store is never touched then.
    static func expected(forFile url: URL) throws -> Expected {
        let file = try BackupContentSummary.of(file: url)
        let scratch = try ModelContainer(for: AppSchema.makeSchema(),
                                         configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        _ = try BackupSnapshotImporter.importFullBackupJSON(from: url, modelContainer: scratch, applyingDeviceSideEffects: false)
        let context = ModelContext(scratch)
        let imported = try BackupContentSummary.of(store: context)
        guard imported.verifiedCounts == file.verifiedCounts else {
            throw ImportSafetyError.snapshotMismatch("the file holds \(file.verifiedCounts) (sessions, history, custom exercises, blocks) but importing it gives \(imported.verifiedCounts)")
        }
        return Expected(fileSHA256: try sha256(of: url), counts: file.verifiedCounts, digest: try digest(of: context))
    }
}

/// Gets a backup into a LOCAL temporary file before anything is imported: an iCloud file is downloaded first (with a timeout), and every file is
/// read under file coordination and copied. A failure changes nothing (no store access happens here) and leaves no temp file behind.
struct BackupFileMaterializer {
    enum Failure: LocalizedError {
        case timedOut(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .timedOut(let name): return "\(name) did not finish downloading from iCloud in time. Check your connection and try again. Nothing was changed."
            case .failed(let why): return "Couldn't get the backup file (\(why)). Nothing was changed."
            }
        }
    }

    var isUbiquitous: (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) }
    var startDownload: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
    /// A coordinated READ copy: for an iCloud item that is not on the device yet, the coordinated read is what waits for the download.
    var coordinatedCopy: (URL, URL) throws -> Void = { source, destination in
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            do { try FileManager.default.copyItem(at: readable, to: destination) } catch { copyError = error }
        }
        if let e = coordinationError ?? copyError { throw e }
    }
    var timeout: TimeInterval = 60
    var temporaryDirectory: URL = FileManager.default.temporaryDirectory

    /// The local temp copy (the caller owns and removes it). `status` is told what is happening ("Downloading from iCloud…").
    /// The copy runs off the main thread and is abandoned after `timeout`: a late finish removes its own temp file, so a timed-out attempt leaves nothing.
    func materialize(_ url: URL, status: @MainActor (String) -> Void = { _ in }) async throws -> URL {
        let name = url.lastPathComponent
        if isUbiquitous(url) {
            await status("Downloading from iCloud…")
            do { try startDownload(url) } catch { throw Failure.failed(error.localizedDescription) }
        } else {
            await status("Preparing the backup…")
        }
        let copy = temporaryDirectory.appendingPathComponent("restore_\(UUID().uuidString).json")
        let copier = coordinatedCopy, limit = timeout
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let gate = OneShot()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try copier(url, copy)
                    if gate.claim() { continuation.resume(returning: copy) } else { try? FileManager.default.removeItem(at: copy) }   // abandoned: clean up after itself
                } catch {
                    try? FileManager.default.removeItem(at: copy)
                    if gate.claim() { continuation.resume(throwing: Failure.failed(error.localizedDescription)) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
                if gate.claim() { continuation.resume(throwing: Failure.timedOut(name)) }
            }
        }
    }

    /// Lets exactly one of the copy and the timeout answer.
    private final class OneShot {
        private let lock = NSLock()
        private var taken = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if taken { return false }; taken = true; return true }
    }
}

/// THE import path. Settings' import and "Restore pre-import state" both go through it, so both snapshot first.
enum BackupRestoreCoordinator {
    private static func recordSentinel(_ sentinel: DataSentinelStore, _ container: ModelContainer) {
        if let count = try? BackupContentSummary.of(store: ModelContext(container)).completedSessions { sentinel.record(count) }
    }

    typealias Importer = (URL, ModelContainer) throws -> BackupSnapshotImportResult

    /// `importer` substitutes the real importer (tests whose importer fails AFTER changing the store; the old recovery path serves those).
    /// With the real importer the restore is one transaction (see `BackupSnapshotImporter`), so:
    ///  - the file is imported into a scratch store FIRST (`RestoreFingerprint.expected`): a file that cannot be restored fails here, before a
    ///    snapshot, a marker or the live store exist;
    ///  - a failure before the importer's one save leaves the live store exactly as it was, and no recovery re-import is run;
    ///  - a failure after it leaves the restored data in place and the marker (with what the store should hold) for the launch to finish.
    /// `beforeCommit` / `afterCommit` are test seams for a forced fault between the wipe-and-inserts and the one save, and right after it.
    @discardableResult
    static func restore(from url: URL, container: ModelContainer, snapshotDirectory: URL = PreImportSnapshots.defaultDirectory(),
                        now: Date = Date(), preserveExistingMarker: Bool = false, sentinel: DataSentinelStore = DataSentinelStore(),
                        defaults: UserDefaults = .standard, importer: Importer? = nil,
                        beforeCommit: (() throws -> Void)? = nil, afterCommit: (() throws -> Void)? = nil) throws -> BackupSnapshotImportResult {
        let usesRealImporter = importer == nil
        var expected: RestoreFingerprint.Expected?
        if usesRealImporter {
            do { expected = try RestoreFingerprint.expected(forFile: url) }
            catch { throw NSError(domain: "BackupRestore", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "This backup can't be restored: \(error.localizedDescription) Nothing was changed."]) }
        }
        let context = ModelContext(container)
        let snapshot = try PreImportSnapshots.take(from: context, in: snapshotDirectory, now: now)   // throws: import never starts
        // Marker: present for the whole import, removed only after it (PR rebuild and final save included) succeeded or the
        // old data was put back in-process. A kill in between leaves it for the next launch to find.
        if let snapshot, !preserveExistingMarker {
            do { try InterruptedImportMarker.write(snapshot: snapshot.url, startedAt: now, expected: expected, in: snapshotDirectory) }
            catch { throw ImportSafetyError.snapshotFailed("could not write the import marker: \(error.localizedDescription)") }
        }
        let progress = ImportProgress()
        let run: Importer = importer ?? { try BackupSnapshotImporter.importFullBackupJSON(from: $0, modelContainer: $1, progress: progress, beforeCommit: beforeCommit, afterCommit: afterCommit) }
        do {
            let result = try run(url, container)
            if usesRealImporter { RestoreSideEffects.clearCompletionFlags(in: defaults) }
            InterruptedImportMarker.clear(in: snapshotDirectory)
            recordSentinel(sentinel, container)          // a legitimate import: the new store is the baseline
            return result
        } catch {
            if usesRealImporter {
                if !progress.committed {
                    // The one save never happened (the context rolled back): the store is exactly as it was. Nothing to put back.
                    if snapshot != nil, !preserveExistingMarker { InterruptedImportMarker.clear(in: snapshotDirectory) }
                    throw NSError(domain: "BackupRestore", code: 4, userInfo: [NSLocalizedDescriptionKey:
                        "\(error.localizedDescription) Nothing was changed."])
                }
                // Committed: the store holds the restored data (a step AFTER the save threw). Finish the projections once more: if that works the
                // restore is complete and succeeds; if not, the marker stays and the next launch finishes them (it sees the store matches what the
                // marker expects).
                let finishContext = ModelContext(container)
                do {
                    try RestoreSideEffects.finish(in: finishContext, defaults: defaults)
                } catch let finishError {
                    throw NSError(domain: "BackupRestore", code: 5, userInfo: [NSLocalizedDescriptionKey:
                        "Your backup was restored, but the last step (\(finishError.localizedDescription)) did not finish. Reopen the app and it will finish by itself."])
                }
                InterruptedImportMarker.clear(in: snapshotDirectory)
                recordSentinel(sentinel, container)
                let counts = expected?.counts ?? [0, 0, 0, 0]
                return BackupSnapshotImportResult(mesoBlockCount: counts[3], sessionCount: counts[0], sessionHistoryCount: counts[1],
                                                  exerciseNoteCount: (try? finishContext.fetchCount(FetchDescriptor<ExerciseNote>())) ?? 0,
                                                  customExerciseCount: counts[2])
            }
            // The importer may have changed the store before it failed; put the old data back from the snapshot.
            // The snapshot file is never deleted here, whatever happens.
            guard let snapshot else { throw error }
            do {
                _ = try run(snapshot.url, container)
            } catch let recoveryError {
                throw NSError(domain: "BackupRestore", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    "\(error.localizedDescription) Putting your previous data back also failed (\(recoveryError.localizedDescription)). It is saved: restore it from Settings → Backup & Restore → Restore → Restore pre-import state."])
            }
            // recovered in-process (not when this restore is itself the answer to an older interrupted import: that marker
            // points at the good snapshot, and the store was only put back to the half-imported state)
            if !preserveExistingMarker { InterruptedImportMarker.clear(in: snapshotDirectory) }
            recordSentinel(sentinel, container)
            throw NSError(domain: "BackupRestore", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "\(error.localizedDescription) Your previous data was put back."])
        }
    }
}

/// Launch gate: backfills run only once any interrupted restore has been answered.
@MainActor
final class StartupGate: ObservableObject {
    static let shared = StartupGate()

    struct Interrupted: Equatable {
        let snapshotURL: URL
        let snapshotDate: Date
        var message: String { "A restore was interrupted. Restore your data from \(snapshotDate.formatted(date: .abbreviated, time: .shortened))?" }
    }

    @Published private(set) var interrupted: Interrupted?
    @Published private(set) var errorMessage: String?

    /// The store opened with no completed sessions although the last successful launch had some.
    struct MissingData: Equatable { let expectedSessions: Int }
    @Published private(set) var missingData: MissingData?
    @Published private(set) var newestBackup: AutoBackupFile?
    @Published private(set) var newestBackupSummary: BackupContentSummary?
    @Published private(set) var backupLookupDone = false
    @Published private(set) var missingDataError: String?
    /// What the lookup is doing right now ("Downloading from iCloud…"); nil when idle.
    @Published private(set) var lookupStatus: String?
    /// The newest backup could not be fetched (iCloud download failed or timed out) or could not be read. The walk STOPS here: an older backup is only
    /// looked at when the user chooses "Use an older backup".
    struct UnavailableBackup: Equatable { let date: Date; let reason: String }
    @Published private(set) var unavailableBackup: UnavailableBackup?
    /// The lookup walk: candidates newest first (one per file name), and the next one to try.
    private var candidates: [AutoBackupFile] = []
    private var nextCandidate = 0
    private var walkID = 0
    private var lookup: Task<Void, Never>?
    /// The local temp copy of `newestBackup`, which the restore reads. The gate owns it and removes it on restore or abandon.
    private var keptCopy: URL?
    static let missingDataMessage = "Your training data wasn't found. Nothing has been changed."
    /// Set once when a marker's safety copy is missing; the app carries on and shows a one-time, non-blocking alert.
    @Published var showsMissingSnapshotNotice = false
    static let missingSnapshotMessage = "A restore was interrupted and its safety copy is missing. Your data may be incomplete — import your latest export from Files."
    private var container: ModelContainer?
    private let directory: URL
    private let backfills: @MainActor (ModelContainer) -> Void
    private let backupFirst: (@MainActor (ModelContainer) async -> Result<AutoBackupFile?, Error>)?
    /// Holds an upgrade launch back until its pre-backfill backup is verified, or the lifter types CONTINUE.
    let startupGuard: SeedBackupGuard
    /// True from the moment the launch work starts until the backfills have run (the app shows a wait screen, not data).
    @Published private(set) var launching = false
    private let onContinueWithoutBackup: @MainActor () -> Void

    /// An older store file holds more completed sessions than the store the app opened: asked once, never silently moved.
    @Published private(set) var legacyOffer: LegacyStoreRelocation.Finding?
    @Published private(set) var legacyError: String?
    private let legacyFinder: (@MainActor (ModelContainer, Int) -> LegacyStoreRelocation.Finding?)?
    private let offered: LegacyStoreRelocation.OfferedStore

    /// The default look (see `LegacyStoreRelocation.defaultFinder`).
    static let defaultLegacyFinder: @MainActor (ModelContainer, Int) -> LegacyStoreRelocation.Finding? = LegacyStoreRelocation.defaultFinder
    private let sentinel: DataSentinelStore
    private let findBackups: @Sendable () -> [AutoBackupFile]
    /// Same shape as `BackupFileMaterializer.materialize`: gets a backup into a local temp copy (downloading it from iCloud first).
    typealias Materialize = (URL, @MainActor (String) -> Void) async throws -> URL
    static let defaultMaterialize: Materialize = { url, status in try await BackupFileMaterializer().materialize(url, status: status) }
    private let materialize: Materialize
    private let isICloudItem: @Sendable (URL) -> Bool
    private let log: (String) -> Void

    /// `backupFirst` runs after the interrupted-import check has been answered and BEFORE any backfill, and the backfills wait
    /// for it: the automatic backup for a new build is exported, verified and placed here, of the data as it was before the
    /// backfills touch it. If it fails the backfills are held behind a prompt (Back up now / type CONTINUE). nil = no backup
    /// step (tests that only look at the order of the rest).
    init(directory: URL = PreImportSnapshots.defaultDirectory(),
         sentinel: DataSentinelStore = DataSentinelStore(),
         backupFirst: (@MainActor (ModelContainer) async -> Result<AutoBackupFile?, Error>)? = { await AutoBackupService.shared.backUpIfBuildChanged(container: $0) },
         onContinueWithoutBackup: @escaping @MainActor () -> Void = { AutoBackupService.shared.recordLaunchWithoutBackup() },
         legacyFinder: (@MainActor (ModelContainer, Int) -> LegacyStoreRelocation.Finding?)? = StartupGate.defaultLegacyFinder,
         offered: LegacyStoreRelocation.OfferedStore = LegacyStoreRelocation.OfferedStore(),
         runBackfills: @escaping @MainActor (ModelContainer) -> Void = { StartupBackfills.run(using: $0, clean: BackfillCleanFlags()) },
         findBackups: @escaping @Sendable () -> [AutoBackupFile] = StartupGate.defaultFindBackups,
         materialize: @escaping Materialize = StartupGate.defaultMaterialize,
         isICloudItem: @escaping @Sendable (URL) -> Bool = { FileManager.default.isUbiquitousItem(at: $0) },
         log: @escaping (String) -> Void = { print($0) }) {
        self.log = log
        self.sentinel = sentinel
        self.findBackups = findBackups
        self.materialize = materialize
        self.isICloudItem = isICloudItem
        self.directory = directory
        self.backupFirst = backupFirst
        self.legacyFinder = legacyFinder
        self.offered = offered
        self.onContinueWithoutBackup = onContinueWithoutBackup
        self.startupGuard = SeedBackupGuard(backup: backupFirst ?? { _ in .success(nil) })
        self.backfills = runBackfills
    }

    private func finishLaunch(_ container: ModelContainer, completed: Int) {
        backfills(container)
        if completed >= 0 {
            sentinel.record(completed)                        // after a successful launch
            log("ℹ️ Data sentinel: wrote \(completed), reads back \(sentinel.completedSessions)")
        }
        launching = false
    }

    /// Automatic backups, newest first: the iCloud folder and the local fallback folder.
    static let defaultFindBackups: @Sendable () -> [AutoBackupFile] = {
        let primary = AutoBackupDestination.resolve().directory
        let local = AutoBackupDestination.localFallbackDirectory()
        var files = AutoBackupEngine.list(in: primary)
        if local != primary { files += AutoBackupEngine.list(in: local) }
        return files.sorted { $0.date > $1.date }
    }

    /// Everything that starts the app's work goes through here. A store that opened with 0 completed sessions after a launch that
    /// had some is treated as missing data: NO backfills and NO automatic backup run until the user answers.
    private func proceed(_ container: ModelContainer) {
        let completed = (try? BackupContentSummary.of(store: ModelContext(container)).completedSessions) ?? -1
        let stored = sentinel.completedSessions
        log("ℹ️ Data sentinel: read stored=\(stored) (\(sentinel.describeSource)), store holds \(completed) completed sessions")
        if completed == 0, stored > 0 {
            log("🛑 Data sentinel: BLOCKING (store has 0 completed sessions, last launch had \(stored)); no backfills, no automatic backup")
            missingData = MissingData(expectedSessions: stored)
            backupLookupDone = false
            Task { await loadNewestBackup() }
            return
        }
        if let finding = legacyFinder?(container, completed) {
            log("ℹ️ Legacy store: offering \(finding.candidate.name) (\(finding.candidate.location.rawValue)): \(finding.candidate.completedSessions) completed sessions vs \(completed) in the current store")
            legacyOffer = finding
            return
        }
        startLaunchWork(container) { [weak self] in self?.finishLaunch(container, completed: completed) }
    }

    /// "Bring it over": export the older store's copy and restore it through the coordinator (snapshot first); the file stays.
    func relocateLegacyStore() {
        guard let finding = legacyOffer, let container else { return }
        do {
            try LegacyStoreRelocation.relocate(finding, into: container, snapshotDirectory: directory, sentinel: sentinel)
            offered.markOffered(finding.candidate.url)
            legacyOffer = nil; legacyError = nil
            log("✅ Legacy store: brought \(finding.candidate.name) over")
            NotificationCenter.default.post(name: .didRestoreBackup, object: nil)
            continueAfterLegacyAnswer(container)
        } catch {
            legacyError = "Couldn't bring the older data over: \(error.localizedDescription) Nothing was changed; you can keep using the data you have."
        }
    }

    /// "Not now": remembered, so it is not asked again for this file; the app carries on with the data it opened.
    func declineLegacyStore() {
        guard let finding = legacyOffer, let container else { return }
        offered.markOffered(finding.candidate.url)
        legacyOffer = nil; legacyError = nil
        log("ℹ️ Legacy store: \(finding.candidate.name) declined; not offered again")
        continueAfterLegacyAnswer(container)
    }

    private func continueAfterLegacyAnswer(_ container: ModelContainer) {
        let completed = (try? BackupContentSummary.of(store: ModelContext(container)).completedSessions) ?? -1
        startLaunchWork(container) { [weak self] in self?.finishLaunch(container, completed: completed) }
    }

    /// The pre-backfill backup (awaited), then `work`. Without a backup step `work` runs at once.
    private func startLaunchWork(_ container: ModelContainer, then work: @escaping @MainActor () -> Void) {
        guard backupFirst != nil else { work(); return }
        launching = true
        startupGuard.run(container: container, onContinueWithoutBackup: onContinueWithoutBackup, proceed: work)
    }

    /// One backup per file name, newest first. When a name exists both locally and in iCloud the local file is the one kept.
    static func dedupedByName(_ files: [AutoBackupFile], isICloudItem: (URL) -> Bool) -> [AutoBackupFile] {
        var byName: [String: AutoBackupFile] = [:]
        for f in files {
            let name = f.url.lastPathComponent
            if let have = byName[name] {
                if isICloudItem(have.url) && !isICloudItem(f.url) { byName[name] = f }
            } else {
                byName[name] = f
            }
        }
        return byName.values.sorted { $0.date > $1.date }
    }

    /// Looks for the newest backup that decodes and holds completed sessions, newest first. Each candidate is fetched to a local copy
    /// (iCloud files are downloaded first) and read from the copy, both off the main thread. A candidate that cannot be fetched STOPS
    /// the walk in the "unavailable" state; an older backup is never offered unless the user asks for it.
    func loadNewestBackup() async {
        if let running = lookup { await running.value; return }        // one lookup at a time: a second caller joins it
        let task = Task { await runLookup() }
        lookup = task
        await task.value
    }

    private func runLookup() async {
        defer { lookup = nil }
        walkID += 1
        let id = walkID
        discardKeptCopy()
        newestBackup = nil; newestBackupSummary = nil; unavailableBackup = nil; lookupStatus = nil
        backupLookupDone = false
        let finder = findBackups
        let files = await Task.detached(priority: .utility) { finder() }.value
        guard id == walkID else { return }
        candidates = Self.dedupedByName(files, isICloudItem: isICloudItem)
        nextCandidate = 0
        await walk(id)
    }

    /// "Try again": the same backup that could not be fetched.
    func retryUnavailableBackup() async {
        guard unavailableBackup != nil else { return }
        walkID += 1
        discardKeptCopy()
        await walk(walkID)
    }

    /// "Use an older backup": carry on from the candidate after the one that could not be fetched.
    func useOlderBackup() async {
        guard unavailableBackup != nil else { return }
        walkID += 1
        discardKeptCopy()
        nextCandidate += 1
        await walk(walkID)
    }

    private func walk(_ id: Int) async {
        unavailableBackup = nil; backupLookupDone = false
        while nextCandidate < candidates.count {
            let f = candidates[nextCandidate]
            lookupStatus = "Looking for a backup…"
            let copy: URL
            do {
                copy = try await materialize(f.url, { [weak self] text in if self?.walkID == id { self?.lookupStatus = text } })
            } catch {
                guard id == walkID else { return }
                lookupStatus = nil
                unavailableBackup = UnavailableBackup(date: f.date, reason: error.localizedDescription)
                log("⚠️ Missing-data recovery: the newest backup \(f.url.lastPathComponent) could not be fetched (\(error.localizedDescription)); not looking at older ones")
                return
            }
            let read = await Task.detached(priority: .utility) { Result { try BackupContentSummary.of(file: copy) } }.value
            guard id == walkID else { try? FileManager.default.removeItem(at: copy); return }
            let summary: BackupContentSummary
            switch read {
            case .success(let s): summary = s
            case .failure(let error):
                // fetched but not a readable backup: like a failed fetch, never a reason to quietly offer an older one
                try? FileManager.default.removeItem(at: copy)
                lookupStatus = nil
                unavailableBackup = UnavailableBackup(date: f.date, reason: "The backup file could not be read (\(error.localizedDescription)). Nothing was changed.")
                log("⚠️ Missing-data recovery: the newest backup \(f.url.lastPathComponent) was fetched but could not be read (\(error.localizedDescription)); not looking at older ones")
                return
            }
            if summary.completedSessions > 0 {
                keptCopy = copy
                newestBackup = f; newestBackupSummary = summary
                lookupStatus = nil; backupLookupDone = true
                return
            }
            try? FileManager.default.removeItem(at: copy)     // nothing to restore from it: not kept
            nextCandidate += 1
        }
        lookupStatus = nil; backupLookupDone = true
    }

    private func discardKeptCopy() {
        if let copy = keptCopy { try? FileManager.default.removeItem(at: copy) }
        keptCopy = nil
    }

    /// The one option: restore the newest verified backup, from its local copy, through the coordinator (snapshot, marker and sentinel included).
    func restoreNewestBackup() {
        guard let container, newestBackup != nil, let copy = keptCopy else { return }
        do {
            try BackupRestoreCoordinator.restore(from: copy, container: container, snapshotDirectory: directory, sentinel: sentinel)
            discardKeptCopy()
            missingData = nil; missingDataError = nil
            NotificationCenter.default.post(name: .didRestoreBackup, object: nil)
            startLaunchWork(container) { [weak self] in self?.backfills(container); self?.launching = false }
        } catch {
            missingDataError = "Restore failed: \(error.localizedDescription) Nothing was changed."
        }
    }

    static let continueWord = "CONTINUE"
    static func acceptsContinue(typed: String) -> Bool { typed.trimmingCharacters(in: .whitespaces) == continueWord }

    /// Only offered when there is no backup to restore (the data is already gone and there is no other way forward), and only
    /// after the word CONTINUE has been typed: the app then treats the empty store as the real one.
    @discardableResult
    func continueWithEmptyData(typed: String) -> Bool {
        guard Self.acceptsContinue(typed: typed), let container, backupLookupDone, newestBackup == nil else { return false }
        sentinel.record(0)
        discardKeptCopy()
        missingData = nil
        startLaunchWork(container) { [weak self] in self?.backfills(container); self?.launching = false }
        return true
    }

    /// Called where the app used to run its backfills. With an interrupted-import marker it holds them back and raises the prompt.
    func begin(container: ModelContainer) {
        self.container = container
        BackupSnapshotExporter.removeLeftoverExports(purpose: "auto")    // before this launch's first export
        guard let marker = InterruptedImportMarker.read(in: directory) else { proceed(container); return }
        // A kill after the importer's one commit but before the marker was cleared leaves a marker for an import that DID complete. When the
        // marker knows what the store should hold and the store holds exactly that, finish silently (the projections, the completion flags,
        // the sentinel) and carry on: only a store that does not match is a real interrupted restore worth asking about.
        if let expected = marker.expected, Self.storeMatches(expected, container: container) {
            do {
                try RestoreSideEffects.finish(in: ModelContext(container))
                InterruptedImportMarker.clear(in: directory)
                if let completed = try? BackupContentSummary.of(store: ModelContext(container)).completedSessions { sentinel.record(completed) }
                log("✅ Restore finished at launch: the store already held the backup the interrupted restore was importing; no prompt")
            } catch {
                // Leave the marker: the next launch tries again. The data itself is the restored data, so the app carries on.
                log("⚠️ Restore finish at launch failed (\(error.localizedDescription)); the marker stays for the next launch")
            }
            proceed(container)
            return
        }
        guard let snapshot = marker.resolvedSnapshotURL(in: directory) else {
            // nothing to restore from: tell the user once (the marker is deleted, so this never repeats), do not block the app
            InterruptedImportMarker.clear(in: directory)
            showsMissingSnapshotNotice = true
            proceed(container)
            return
        }
        let date = PreImportSnapshots.list(in: directory).first { $0.url.lastPathComponent == snapshot.lastPathComponent }?.date ?? marker.startedAt
        interrupted = Interrupted(snapshotURL: snapshot, snapshotDate: date)
    }

    /// True when the live store holds exactly what a completed import of the marker's backup leaves (counts, then the content digest).
    static func storeMatches(_ expected: RestoreFingerprint.Expected, container: ModelContainer) -> Bool {
        let context = ModelContext(container)
        guard let summary = try? BackupContentSummary.of(store: context), summary.verifiedCounts == expected.counts else { return false }
        return (try? RestoreFingerprint.digest(of: context)) == expected.digest
    }

    /// "Restore": the coordinator restores from the marker's snapshot (snapshotting the half-imported state first).
    func restore() {
        guard let pending = interrupted, let container else { return }
        do {
            try BackupRestoreCoordinator.restore(from: pending.snapshotURL, container: container, snapshotDirectory: directory,
                                                 preserveExistingMarker: true)
            // the coordinator cleared the marker on success
            interrupted = nil
            NotificationCenter.default.post(name: .didRestoreBackup, object: nil)
            proceed(container)
        } catch {
            errorMessage = "Restore failed: \(error.localizedDescription) Your data is saved and the prompt will appear again on the next launch."
            // the marker stays; the app stays blocked on this answer until the user keeps current data or restore succeeds
        }
    }

    /// "Keep current data": drops the marker and carries on.
    func keepCurrentData() {
        InterruptedImportMarker.clear(in: directory)
        interrupted = nil
        if let container { proceed(container) }
    }

    func dismissError() { errorMessage = nil }
}


/// True while Settings is restoring a backup. The root view is rebuilt twice (before and after the data lands); while this is
/// set, a rebuilt root that sees the still-empty store must not present the first-run welcome sheet.
@MainActor
enum RestoreActivity {
    static var inProgress = false
}
