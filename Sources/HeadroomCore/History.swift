import Foundation
import CSQLite

public struct ObservedApp: Codable {
    public let key: String
    public let name: String
    public let session: String
    public let bytes: UInt64
    public let partial: Bool
    public init(key: String, name: String, session: String, bytes: UInt64, partial: Bool = false) {
        self.key = key; self.name = name; self.session = session; self.bytes = bytes; self.partial = partial
    }
    public static func from(_ apps: [AppMemory]) -> [ObservedApp] {
        apps.compactMap { row in
            guard let bytes = row.bytes else { return nil }
            return ObservedApp(key: row.app.bundleIdentifier ?? row.app.name, name: row.app.name,
                               session: "\(row.app.pid):\(row.app.launchDate?.timeIntervalSince1970 ?? 0)",
                               bytes: bytes, partial: row.unreadableCount > 0)
        }
    }
}

public struct Recommendation: Identifiable {
    public let title: String
    public let detail: String
    public var id: String { title }
}
public struct TrendPoint: Identifiable {
    public let date: Date
    public let usedGB: Double
    public let swapGB: Double
    public var id: Date { date }
}
public struct AppTrend {
    public let name: String
    public var first: ObservedApp
    public var latest: ObservedApp
    public var firstAt: Date
    public var latestAt: Date
    public var peak: UInt64
    public var count: Int
}
public struct TrendSummary {
    public var sampleCount = 0
    public var observedMinutes: Double = 0
    public var pressuredMinutes: Double = 0
    public var peakSwap: UInt64 = 0
    public var swapChange: Int64 = 0
    public var latestAt: Date?
    public var latestPressure: Pressure = .unknown
    public var latestApps: [ObservedApp] = []
    public var appTrends: [AppTrend] = []
    public var points: [TrendPoint] = []
    public var diskPoints: [DiskPoint] = []
    public var latestDiskFree: UInt64?
    public var latestDiskPurgeable: UInt64?
    public var latestDiskTotal: UInt64?
    public var diskRateGBPerDay: Double?
    public var daysUntilFull: Double?
    public var consumers = ConsumerScan()
    public var recommendations: [Recommendation] = []
    public var pressuredFraction: Double { observedMinutes > 0 ? pressuredMinutes / observedMinutes : 0 }
    public init() {}
}

public enum TrendAdvice {
    public static func recommend(_ summary: TrendSummary) -> [Recommendation] {
        var result: [Recommendation] = []
        let pressured = summary.latestPressure == .warning || summary.latestPressure == .critical
        if pressured {
            let largest = summary.latestApps.filter { !$0.partial && $0.key != "com.apple.finder" }.max { $0.bytes < $1.bytes }
            result.append(.init(title: "Reduce current memory pressure",
                                detail: largest.map { "\($0.name) is the largest measured app at \(MemoryFormat.string($0.bytes)). If you aren't using it, save your work and quit it. Otherwise close unneeded tabs, windows, or active tasks." }
                                ?? "Save your work and close an app or task you no longer need. Pressure is \(summary.latestPressure.title.lowercased())."))
        }
        let growth = summary.appTrends.filter {
            !$0.first.partial && !$0.latest.partial && $0.latest.session == $0.first.session &&
            $0.count >= 4 && $0.latestAt.timeIntervalSince($0.firstAt) >= 15 * 60 &&
            $0.latest.bytes > $0.first.bytes && $0.latest.bytes - $0.first.bytes >= 1_073_741_824 &&
            Double($0.latest.bytes) >= Double($0.first.bytes) * 1.5
        }.sorted { ($0.latest.bytes - $0.first.bytes) > ($1.latest.bytes - $1.first.bytes) }.first
        if let growth {
            result.append(.init(title: "Watch \(growth.name)'s growth",
                                detail: "Its measured footprint grew by \(MemoryFormat.string(growth.latest.bytes - growth.first.bytes)) in \(Int(growth.latestAt.timeIntervalSince(growth.firstAt) / 60)) minutes during the same app session. Check active tasks; if growth continues, save and restart the app. Growth alone doesn't prove a leak."))
        }
        if summary.observedMinutes >= 30 && summary.pressuredFraction >= 0.25 {
            result.append(.init(title: "Reduce the apps running together",
                                detail: "Pressure was elevated or critical for \(Int(summary.pressuredMinutes.rounded())) of \(Int(summary.observedMinutes.rounded())) observed minutes in the last 24 hours. Try fewer simultaneous browser and AI tasks. If this repeats over several days during normal work, more RAM may fit your workload."))
        }
        if pressured && summary.observedMinutes >= 20 && summary.swapChange >= 536_870_912 {
            result.append(.init(title: "Watch the increase in swap",
                                detail: "Swap increased by \(MemoryFormat.string(UInt64(summary.swapChange))) across this observation window. Reduce active memory demand and check whether pressure recovers. Swap can stay allocated after pressure improves."))
        }
        if result.isEmpty && summary.latestDiskFree == nil {
            result.append(.init(title: summary.observedMinutes < 15 ? "Building your baseline" : "No action suggested",
                                detail: summary.observedMinutes < 15 ? "Let Headroom observe your usual workflow for at least 15 minutes. Recommendations will use your measured pressure and app trends." : "The recorded window doesn't show sustained pressure or qualifying app growth. Keep your current workflow and review again if pressure rises."))
        }
        return Array(result.prefix(5))
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private enum SQLValue { case text(String), number(Double), integer(Int64), null }
private struct HistoryError: LocalizedError {
    let detail: String
    /// SQLite's result code, when SQLite reported the problem.
    var code: Int32 = SQLITE_OK
    var errorDescription: String? { detail }
}

/// Confined to the monitor's utility queue. No process paths or window titles are stored.
public final class HistoryStore {
    /// Named after the bundle ID, not "Headroom": an unrelated app called
    /// Headroom (the `headroom` Homebrew cask) uses Application Support/Headroom,
    /// and its zap trashes that folder.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("org.headroom.app", isDirectory: true)
    }
    /// Where builds up to 0.8.0 kept data. Shared by name with that other app,
    /// so files move only when log.md carries this app's header.
    public static var legacyDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Headroom", isDirectory: true)
    }
    static let legacyLogHeader = "# Headroom observations"
    /// Written to the new folder before the first file moves and removed after
    /// the last, so a launch that finds it finishes an interrupted move.
    static let migrationMarker = ".moving-from-legacy-folder"
    static let databaseName = "history.sqlite"
    private static let databaseSidecars = ["history.sqlite-wal", "history.sqlite-shm"]

    /// What a launch should do about the legacy folder.
    public enum LegacyMigrationDecision: Equatable {
        /// No other copy is running: move whatever there is to move.
        case migrate
        /// Another copy is running and nothing is waiting in the legacy folder.
        case proceed
        /// Another copy is running and the legacy folder still holds this app's
        /// files, which that copy may have open. Leave both folders alone: moving
        /// would pull the database from under it, and opening the new folder
        /// would start an empty history there that blocks the move for good.
        case wait
    }
    /// `runningPIDs` are the running applications with this app's bundle
    /// identifier (builds up to 0.8.0 share it); `pending` is only asked when
    /// one of them isn't this process.
    public static func legacyMigrationDecision(ownPID: Int32, runningPIDs: [Int32],
                                               pending: @autoclosure () -> Bool) -> LegacyMigrationDecision {
        guard runningPIDs.contains(where: { $0 != ownPID }) else { return .migrate }
        return pending() ? .wait : .proceed
    }

    /// True when `migrateLegacyDirectory` would move something: the legacy
    /// log.md is this app's, and the new folder either has no history and no
    /// log yet or holds the marker of an interrupted move.
    public static func legacyMigrationPending(from legacy: URL = legacyDirectory, to current: URL = defaultDirectory) -> Bool {
        // An unreadable ownership log is not proof that starting fresh is safe.
        (try? needsLegacyMove(from: legacy, to: current)) ?? true
    }

    private static func needsLegacyMove(from legacy: URL, to current: URL) throws -> Bool {
        let fm = FileManager.default
        let interrupted = fm.fileExists(atPath: current.appendingPathComponent(migrationMarker).path)
        let hasHistory = fm.fileExists(atPath: current.appendingPathComponent(databaseName).path)
            || fm.fileExists(atPath: current.appendingPathComponent("log.md").path)
        guard interrupted || !hasHistory else { return false }
        let log = legacy.appendingPathComponent("log.md")
        // A folder named log.md is not a log this app wrote. Opening one
        // fails with an error that names no cause, so it is ruled out first.
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: log.path, isDirectory: &isFolder), isFolder.boolValue { return false }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: log) }
        catch where isNotReadableLog(error) { return false }
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: legacyLogHeader.utf8.count) ?? Data()
        return String(decoding: prefix, as: UTF8.self) == legacyLogHeader
    }

    /// True when the legacy folder holds a log.md this app wrote: the proof
    /// that a build up to 0.8.0 ran here, also while its files are still
    /// waiting to move. Any doubt (missing, unreadable, another app's) is
    /// false, because the answer decides whether Limits starts switched on.
    public static func legacyLogIsOurs(in legacy: URL = legacyDirectory) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: legacy.appendingPathComponent("log.md")) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: legacyLogHeader.utf8.count) else { return false }
        return String(decoding: prefix, as: UTF8.self) == legacyLogHeader
    }

    /// True when log.md can't be opened because nothing is there (ENOENT),
    /// the legacy path isn't a folder (ENOTDIR), or reading it is denied
    /// (EACCES). Builds up to 0.8.0 always wrote a log.md their user could
    /// read, so such a folder holds no history of this app's to move. Other
    /// errors may pass, and leave the move to a later launch.
    static func isNotReadableLog(_ error: Error) -> Bool {
        let error = error as NSError
        // Cocoa folds ENOTDIR into 512 (an unknown write error) and EACCES
        // into 257 or 513; the POSIX error underneath says which it was.
        let posix = error.domain == NSPOSIXErrorDomain ? error
            : (error.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0 : nil }
        if let posix { return [ENOENT, ENOTDIR, EACCES].contains(Int32(posix.code)) }
        return error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError, NSFileReadNoPermissionError].contains(error.code)
    }

    public enum MigrationOutcome { case notNeeded, completed, blocked }

    /// Thrown instead of opening history while `migrateLegacyDirectory` is
    /// blocked: a new history.sqlite in the new folder would keep the old one
    /// from ever moving there. The next launch tries the move again.
    public struct MoveBlocked: LocalizedError {
        public let legacy: URL
        public let current: URL
        public init(legacy: URL = HistoryStore.legacyDirectory, current: URL = HistoryStore.defaultDirectory) {
            self.legacy = legacy; self.current = current
        }
        public var errorDescription: String? {
            func short(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }
            return "History is off for now because Headroom couldn't finish moving it from \(short(legacy)) to \(short(current)). Quit any other copies of Headroom, check that both folders can be opened and that the disk has free space, then open Headroom again."
        }
    }

    /// Moves this app's files (history, quota cache, kept archives, log) out of
    /// the legacy folder. Does nothing unless
    /// the legacy log.md is this app's, and then only when the new folder has no
    /// history or log yet, or when an earlier move was interrupted. Nothing in
    /// the new folder is ever replaced, and anything else in the legacy folder
    /// (such as the development `signing/` keychain from scripts/sign.sh) stays
    /// where it is. Call before anything opens history or the cache.
    ///
    /// The write-ahead log is folded into history.sqlite first, so one rename
    /// carries every committed sample. log.md goes last: while anything is left
    /// to move, the legacy folder still says whose it is.
    @discardableResult
    public static func migrateLegacyDirectory(from legacy: URL = legacyDirectory, to current: URL = defaultDirectory) -> MigrationOutcome {
        migrateLegacyDirectory(from: legacy, to: current, stoppingAfter: .max)
    }

    /// `stoppingAfter` is for checks: the call returns after that many changes
    /// on disk, leaving things as a kill at that point would.
    @discardableResult
    static func migrateLegacyDirectory(from legacy: URL, to current: URL, stoppingAfter limit: Int) -> MigrationOutcome {
        let fm = FileManager.default
        let marker = current.appendingPathComponent(migrationMarker)
        let resuming = fm.fileExists(atPath: marker.path)
        var work = LegacyMove(budget: limit)
        do {
            guard try needsLegacyMove(from: legacy, to: current) else {
                guard resuming else { return .notNeeded }
                if isEmptyFolder(legacy) { try work.remove(legacy) }
                try work.remove(marker)
                return work.failed ? .blocked : .notNeeded
            }
            try fm.createDirectory(at: current, withIntermediateDirectories: true)
            if !resuming {
                try work.spend()
                // Without the marker a later launch couldn't tell an interrupted move from a new history.
                try Data("Headroom is moving its files here from \(legacy.path).\n".utf8).write(to: marker, options: .atomic)
            }
            // A database that is busy belongs to a copy that is still running; a later launch moves it.
            guard try moveDatabase(&work, from: legacy, to: current) else { return .blocked }
            try moveQuotaCache(&work, from: legacy, to: current)
            try moveArchives(&work, from: legacy, to: current)
            // A failed rename is retried by the next launch, which needs log.md and the marker in place.
            guard !work.failed else { return .blocked }
            try work.move(legacy.appendingPathComponent("log.md"), to: current.appendingPathComponent("log.md"))
            // Leave nothing behind for the other app's uninstall to find, but only if it's empty.
            if isEmptyFolder(legacy) { try work.remove(legacy) }
            if !work.failed { try work.remove(marker) }
            return work.failed ? .blocked : .completed
        } catch { return .blocked }
    }

    static let quotaCacheName = "quota-cache.json"

    /// The saved Limits readings move like the other files, unless the new
    /// folder already has a cache: a launch whose move was blocked saves one
    /// there when a poll lands. That one is newer, and nothing in the new
    /// folder is replaced, so the legacy copy is deleted instead. It is a
    /// cache the next poll rebuilds, and left behind it would stay for good
    /// with its plan and account names: log.md moves next, and with it the
    /// only proof that the legacy folder is this app's.
    private static func moveQuotaCache(_ work: inout LegacyMove, from legacy: URL, to current: URL) throws {
        let source = legacy.appendingPathComponent(quotaCacheName)
        let destination = current.appendingPathComponent(quotaCacheName)
        guard work.exists(source), !work.isDirectory(source) else { return }
        try work.move(source, to: destination)
        guard work.exists(source) else { return }
        guard work.exists(destination), !work.isDirectory(destination) else {
            // Keep the ownership log and the only cache so the move can retry.
            work.failed = true
            return
        }
        try work.spend()
        QuotaCache.remove(source)
        if work.exists(source) { work.failed = true }
    }

    /// The saved Limits readings a build up to 0.8.0 left in the legacy
    /// folder, while they are still there: nil unless the folder is this
    /// app's (`legacyLogIsOurs`) and holds the file. While a move is blocked,
    /// whatever clears the saved readings clears this copy too.
    public static func legacyQuotaCache(in legacy: URL = legacyDirectory) -> URL? {
        let cache = legacy.appendingPathComponent(quotaCacheName)
        var isFolder: ObjCBool = false
        guard legacyLogIsOurs(in: legacy),
              FileManager.default.fileExists(atPath: cache.path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        return cache
    }

    /// Finder's .DS_Store doesn't count as content.
    private static func isEmptyFolder(_ url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.filter { $0 != ".DS_Store" }.isEmpty == true
    }

    /// One pass over the legacy folder. Nothing at a destination is replaced.
    private struct LegacyMove {
        struct Stopped: Error {}
        let fm = FileManager.default
        var budget: Int
        var failed = false

        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        func isDirectory(_ url: URL) -> Bool {
            var directory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        }
        mutating func spend() throws {
            guard budget > 0 else { throw Stopped() }
            budget -= 1
        }
        mutating func move(_ source: URL, to destination: URL) throws {
            guard exists(source), !exists(destination) else { return }
            try spend()
            if (try? fm.moveItem(at: source, to: destination)) == nil, exists(source) || !exists(destination) {
                // (Otherwise another launch moved it between the test and the rename.)
                failed = true
            }
        }
        mutating func remove(_ url: URL) throws {
            guard exists(url) else { return }
            try spend()
            if (try? fm.removeItem(at: url)) == nil && exists(url) { failed = true }
        }
    }

    /// False when the legacy database is in use or can't be read for now. The
    /// -wal can hold the newest committed samples (the app doesn't close the
    /// database at quit), and a database opened without it loses them, so the
    /// three files move as a set: the -wal is folded in, history.sqlite moves,
    /// and -wal and -shm follow only to sit next to it. A damaged database
    /// that can't be folded moves the same way, -wal untouched. Nothing moves
    /// onto a database already in the new folder, and a -wal or -shm there
    /// without one is renamed aside first, because pairing files of two
    /// databases can corrupt both.
    private static func moveDatabase(_ work: inout LegacyMove, from legacy: URL, to current: URL) throws -> Bool {
        let source = legacy.appendingPathComponent(databaseName)
        let destination = current.appendingPathComponent(databaseName)
        if work.exists(source) {
            guard !work.exists(destination), foldWriteAheadLog(source) != .retry else { return false }
            // A -wal or -shm with no database beside it can't be this one's.
            // It moves aside under another name, kept, so it can't pair with
            // the database about to arrive and doesn't block the move forever.
            let stamp = Int(Date().timeIntervalSince1970)
            for name in databaseSidecars {
                try work.move(current.appendingPathComponent(name), to: current.appendingPathComponent("\(name).orphaned-\(stamp)"))
            }
            guard !databaseSidecars.contains(where: { work.exists(current.appendingPathComponent($0)) }) else { return false }
            try work.move(source, to: destination)
        }
        // After a fold the sidecars are empty; if it couldn't run (not a
        // readable database) they are the rest of the data. Either way they
        // belong with a database that has moved, including one an interrupted
        // launch moved.
        guard !work.exists(source), work.exists(destination) else { return true }
        for name in databaseSidecars {
            if work.exists(legacy.appendingPathComponent(name)), work.exists(current.appendingPathComponent(name)) { return false }
            try work.move(legacy.appendingPathComponent(name), to: current.appendingPathComponent(name))
        }
        return true
    }

    enum Fold: Equatable {
        /// history.sqlite holds every committed row by itself.
        case folded
        /// Not a database SQLite can use, now or later: move the files as they are.
        case plainFiles
        /// In use by another copy, or a failure a later launch can get past.
        case retry
    }

    /// Checkpoints the legacy database so history.sqlite holds every committed
    /// row by itself. SQLITE_CORRUPT and SQLITE_NOTADB can't improve by
    /// waiting, so the files then move as they are; any other error (BUSY and
    /// LOCKED from a running copy, FULL, IOERR, CANTOPEN, READONLY, ...)
    /// leaves them for a later launch.
    static func foldWriteAheadLog(_ database: URL) -> Fold {
        // Only a real database is handed to SQLite, which discards a -wal it
        // can't pair with one. Anything else moves as plain files.
        guard let handle = try? FileHandle(forReadingFrom: database) else { return .retry }
        defer { try? handle.close() }
        let magic: Data?
        do { magic = try handle.read(upToCount: 16) } catch { return .retry }
        guard magic == Data("SQLite format 3\0".utf8) else { return .plainFiles }
        var db: OpaquePointer?
        var status = sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        if status == SQLITE_OK {
            // Closing the last connection checkpoints, then truncates or
            // deletes the -wal, including one SQLite can't read (which it
            // takes as empty). Only the explicit checkpoint below may: if the
            // fold fails, the -wal moves as it is with its database.
            status = headroom_sqlite3_no_checkpoint_on_close(db)
        }
        if status == SQLITE_OK {
            sqlite3_busy_timeout(db, 1000)
            // A connection learns the journal mode on its first read; a checkpoint before that does nothing.
            status = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
        }
        if status == SQLITE_OK { status = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) }
        sqlite3_close(db)
        switch status & 0xff {
        case SQLITE_OK: return .folded
        case SQLITE_CORRUPT, SQLITE_NOTADB: return .plainFiles
        default: return .retry
        }
    }

    /// Archives the user chose to keep. With no Archives folder in the new
    /// place the whole folder moves; otherwise each archive that isn't there yet.
    private static func moveArchives(_ work: inout LegacyMove, from legacy: URL, to current: URL) throws {
        let source = legacy.appendingPathComponent("Archives", isDirectory: true)
        let destination = current.appendingPathComponent("Archives", isDirectory: true)
        guard work.isDirectory(source) else { return }
        guard work.exists(destination) else { return try work.move(source, to: destination) }
        guard work.isDirectory(destination) else { return }
        for name in try work.fm.contentsOfDirectory(atPath: source.path).sorted() where name != ".DS_Store" {
            try work.move(source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
        }
        if isEmptyFolder(source) { try work.remove(source) }
    }

    public let directory: URL
    public var logURL: URL { directory.appendingPathComponent("log.md") }
    /// record() rewrites log.md at most this often; refreshLog() writes on demand.
    public static let logInterval: TimeInterval = 15 * 60
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// nil until this store writes log.md, so the first record() after opening writes it.
    private var lastLogAt: Date?
    private var sampleCache: SampleCache?
    private var consumerCache: ConsumerScan?
    private var dataVersion: Int64?
    /// When agent_usage and agent_sessions last had the 30-day limit applied
    /// (on open, then by record() at most once a day); nil until it succeeds.
    private var agentRowsPrunedAt: Date?
    /// The database file this store opened, to tell it from a later one at the same path.
    private(set) var openedFile: AgentFileID?
    /// The newest pressure this store wrote, in a sample or as an event of
    /// its own; nil until it writes one.
    private var notedPressure: Pressure?
    /// record() ages agent rows this often. They only grow while Agents is on,
    /// and then each scan prunes them too.
    static let agentPruneInterval: TimeInterval = 86400

    /// Samples, events, hourly agent usage and saved agent sessions older than this are deleted.
    public static let retention: TimeInterval = 30 * 86400

    /// `now` is the clock retention is measured against when the store opens.
    public init(directory: URL = HistoryStore.defaultDirectory, now: Date = Date()) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try open(now: now)
    }
    deinit { sqlite3_close(db) }
    private func open(now: Date) throws {
        do { try openDatabase(now: now) } catch {
            if Self.isDamage(error) { leaveFilesAsTheyAre() }
            throw error
        }
    }
    /// Closing the last connection would otherwise fold in or delete the
    /// -wal, which may be the readable part of a damaged database.
    func leaveFilesAsTheyAre() {
        if let db { _ = headroom_sqlite3_no_checkpoint_on_close(db) }
    }
    /// SQLite says the file's contents are wrong: SQLITE_CORRUPT or
    /// SQLITE_NOTADB, which waiting can't fix. Busy, full, permission and I/O
    /// errors aren't damage.
    public static func isDamage(_ error: Error) -> Bool {
        guard let code = (error as? HistoryError)?.code else { return false }
        return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff)
    }
    static func databaseFile(in directory: URL) -> AgentFileID? {
        var info = stat()
        return stat(directory.appendingPathComponent(databaseName).path, &info) == 0 ? AgentFileID(info) : nil
    }
    /// Moves a damaged database, with its -wal and -shm, into a new folder
    /// under `Damaged`; the names stay the same, so recovery tools can still
    /// pair them. Nothing is deleted or replaced. The sidecars go first: a
    /// -wal left behind could pair with the next database. If a move fails,
    /// the files already moved go back.
    static func setAsideDatabase(in directory: URL, at date: Date) throws -> URL {
        let fm = FileManager.default
        let folder = directory.appendingPathComponent("Damaged", isDirectory: true)
            .appendingPathComponent("\(Int(date.timeIntervalSince1970))-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var moved: [String] = []
        do {
            for name in databaseSidecars + [databaseName] where fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
                try fm.moveItem(at: directory.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                moved.append(name)
            }
        } catch {
            for name in moved.reversed() {
                try? fm.moveItem(at: folder.appendingPathComponent(name), to: directory.appendingPathComponent(name))
            }
            // Only when empty: rmdir refuses a folder that still holds a file.
            rmdir(folder.path)
            throw error
        }
        return folder
    }
    private func openDatabase(now: Date) throws {
        guard sqlite3_open_v2(directory.appendingPathComponent(Self.databaseName).path, &db,
                             SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw HistoryError(detail: "Couldn't open Headroom history.", code: sqlite3_errcode(db))
        }
        openedFile = Self.databaseFile(in: directory)
        sqlite3_busy_timeout(db, 1000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
        try execute("CREATE TABLE IF NOT EXISTS samples (ts REAL PRIMARY KEY, used REAL, total REAL, compressed REAL, swap REAL, pressure INTEGER, apps TEXT, disk_free REAL, disk_purgeable REAL, disk_total REAL)")
        try execute("CREATE TABLE IF NOT EXISTS events (id INTEGER PRIMARY KEY, ts REAL, kind TEXT, app TEXT, detail TEXT)")
        try execute("CREATE INDEX IF NOT EXISTS events_time ON events(ts)")
        try migrate()
        try execute("CREATE TABLE IF NOT EXISTS consumer_sizes (path TEXT PRIMARY KEY, name TEXT, bytes REAL, prev_bytes REAL, scanned_at REAL, prev_scanned_at REAL, partial INTEGER)")
        try execute("CREATE TABLE IF NOT EXISTS consumer_meta (key TEXT PRIMARY KEY, value REAL)")
        // Schema 2: agent session tracking, keyed by transcript file.
        try execute("CREATE TABLE IF NOT EXISTS agent_sessions (\(Self.agentSessionColumns))")
        try execute("CREATE TABLE IF NOT EXISTS agent_scan_meta (key TEXT PRIMARY KEY, value TEXT)")
        // Schema 1: hourly token burn per agent family; rows accumulate.
        try execute("CREATE TABLE IF NOT EXISTS agent_usage (hour REAL, kind TEXT, tokens INTEGER, cost_usd REAL, PRIMARY KEY(hour, kind))")
        try migrateAgentSessions()
        try execute("PRAGMA user_version=2")
        pruneExpired(now: now)
    }
    /// Retention on open: record() and agent scans prune as they write, which
    /// never happens while recording is paused (and, for agent rows, record()
    /// only does daily). Runs before
    /// anything is cached. Best effort, because a busy or full disk shouldn't
    /// keep history from opening; the next open or write tries again.
    private func pruneExpired(now: Date) {
        let cutoff = SQLValue.number(now.addingTimeInterval(-Self.retention).timeIntervalSince1970)
        do {
            try agentTransaction {
                try execute("DELETE FROM samples WHERE ts < ?", [cutoff])
                try execute("DELETE FROM events WHERE ts < ?", [cutoff])
                try deleteExpiredAgentRows(before: cutoff)
            }
            agentRowsPrunedAt = now
        } catch {}
    }
    /// For when Agents is off and no scan runs. Sessions follow
    /// AgentScanner.sessionRetention; a row with no dates at all can't be
    /// aged and stays (a scan drops it). Nothing here is cached by the store.
    private func deleteExpiredAgentRows(before cutoff: SQLValue) throws {
        try execute("DELETE FROM agent_usage WHERE hour < ?", [cutoff])
        try execute("DELETE FROM agent_sessions WHERE COALESCE(last_event_at, started_at) < ?", [cutoff])
    }
    /// A copy that runs for weeks with Agents off opens once: record() ages
    /// agent rows too, daily rather than with every sample. Best effort, like
    /// the prune on open; a failure is retried by the next record().
    private func pruneAgentRowsIfDue(at date: Date) {
        if let last = agentRowsPrunedAt {
            let elapsed = date.timeIntervalSince(last)
            guard elapsed >= Self.agentPruneInterval || elapsed < 0 else { return }
        }
        let cutoff = SQLValue.number(date.addingTimeInterval(-Self.retention).timeIntervalSince1970)
        do {
            try agentTransaction { try deleteExpiredAgentRows(before: cutoff) }
            agentRowsPrunedAt = date
        } catch {}
    }
    /// Databases written before storage tracking lack the disk columns.
    private func migrate() throws {
        let stmt = try statement("PRAGMA table_info(samples)")
        defer { sqlite3_finalize(stmt) }
        var hasDisk = false
        while sqlite3_step(stmt) == SQLITE_ROW {
            if text(stmt, 1) == "disk_free" { hasDisk = true }
        }
        if !hasDisk {
            try execute("ALTER TABLE samples ADD COLUMN disk_free REAL")
            try execute("ALTER TABLE samples ADD COLUMN disk_purgeable REAL")
            try execute("ALTER TABLE samples ADD COLUMN disk_total REAL")
        }
    }
    private func statement(_ sql: String, _ values: [SQLValue] = []) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            let status: Int32
            switch value {
            case .text(let text): status = sqlite3_bind_text(stmt, index, text, -1, sqliteTransient)
            case .number(let number): status = sqlite3_bind_double(stmt, index, number)
            case .integer(let integer): status = sqlite3_bind_int64(stmt, index, integer)
            case .null: status = sqlite3_bind_null(stmt, index)
            }
            if status != SQLITE_OK { sqlite3_finalize(stmt); throw error() }
        }
        return stmt
    }
    private func error() -> HistoryError { HistoryError(detail: db.map { String(cString: sqlite3_errmsg($0)) } ?? "History is unavailable.",
                                                         code: db.map { sqlite3_errcode($0) } ?? SQLITE_OK) }
    private func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        let stmt = try statement(sql, values); defer { sqlite3_finalize(stmt) }
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW { status = sqlite3_step(stmt) }
        guard status == SQLITE_DONE else { throw error() }
    }
    private func text(_ stmt: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
    }

    @discardableResult
    public func record(memory: SystemMemory, apps: [ObservedApp], disk: DiskSpace? = nil, at date: Date = Date()) throws -> TrendSummary {
        guard memory.valid else { return try summary(now: date) }
        // When the disk is nearly full, history itself must not make it worse.
        if Self.diskTooFull(disk) { return try summary(now: date) }
        let oldPressure = try lastPressure()
        let json = String(decoding: try encoder.encode(apps), as: UTF8.self)
        // Rows newer than the cache's range are fetched later; an insert inside it is rare.
        if let cache = sampleCache, date.timeIntervalSince1970 <= cache.hi { sampleCache = nil }
        try execute("INSERT OR REPLACE INTO samples VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [.number(date.timeIntervalSince1970), .number(Double(memory.used)), .number(Double(memory.total)),
                     .number(Double(memory.compressed)), .number(Double(memory.swap)), .number(Double(memory.pressure.rawValue)), .text(json),
                     disk?.valid == true ? .number(Double(disk!.free)) : .null,
                     disk?.valid == true ? .number(Double(disk!.purgeable)) : .null,
                     disk?.valid == true ? .number(Double(disk!.total)) : .null])
        if oldPressure != .unknown && oldPressure != memory.pressure {
            try insertPressureChange(from: oldPressure, to: memory.pressure, at: date)
        }
        notedPressure = memory.pressure
        let cutoff = date.addingTimeInterval(-Self.retention).timeIntervalSince1970
        try execute("DELETE FROM samples WHERE ts < ?", [.number(cutoff)])
        sampleCache?.rows.removeAll { $0.ts < cutoff }
        try execute("DELETE FROM events WHERE ts < ?", [.number(cutoff)])
        pruneAgentRowsIfDue(at: date)
        let summary = try self.summary(now: date)
        if logDue(at: date) { try writeLog(summary: summary, now: date) }
        return summary
    }
    private func lastPressure() throws -> Pressure {
        if let notedPressure { return notedPressure }
        let previous = try statement("SELECT pressure FROM samples ORDER BY ts DESC LIMIT 1")
        defer { sqlite3_finalize(previous) }
        return sqlite3_step(previous) == SQLITE_ROW ? Pressure.fromKernel(Int(sqlite3_column_int(previous, 0))) : .unknown
    }
    private func insertPressureChange(from old: Pressure, to new: Pressure, at date: Date) throws {
        try execute("INSERT INTO events(ts, kind, app, detail) VALUES (?, ?, ?, ?)",
                    [.number(date.timeIntervalSince1970), .text("pressure-change"), .text("System"),
                     .text("\(old.title) → \(new.title)")])
    }
    /// Saves a pressure change between samples as an event only, so a spike
    /// too short for a sample still leaves a trace. Does nothing when the
    /// pressure is the one last written, or when nothing was written yet.
    public func notePressure(_ pressure: Pressure, disk: DiskSpace? = nil, at date: Date = Date()) throws {
        guard pressure != .unknown, !Self.diskTooFull(disk) else { return }
        let old = try lastPressure()
        guard old != pressure else { return }
        if old != .unknown { try insertPressureChange(from: old, to: pressure, at: date) }
        notedPressure = pressure
    }
    /// Events are user actions (quit requests and outcomes); the report shows them right away.
    public func event(kind: String, app: String, detail: String, at date: Date = Date()) throws {
        try execute("INSERT INTO events(ts, kind, app, detail) VALUES (?, ?, ?, ?)",
                    [.number(date.timeIntervalSince1970), .text(kind), .text(app), .text(detail)])
        try writeLog(summary: summary(now: date), now: date)
    }
    /// Rewrites log.md now, e.g. before showing it to the user.
    public func refreshLog(now: Date = Date()) throws {
        try writeLog(summary: summary(now: now), now: now)
    }
    private func logDue(at date: Date) -> Bool {
        guard let lastLogAt else { return true }
        let elapsed = date.timeIntervalSince(lastLogAt)
        return elapsed >= Self.logInterval || elapsed < 0
    }
    public func summary(now: Date = Date()) throws -> TrendSummary {
        var result = TrendSummary()
        let start = now.addingTimeInterval(-86400)
        let rows = try windowRows(from: start.addingTimeInterval(-90).timeIntervalSince1970, through: now.timeIntervalSince1970, start: start)
        var previous: (Date, Pressure)?
        var trends: [String: AppTrend] = [:]
        var firstSwap: UInt64?
        var lastChart = Date.distantPast
        var latestChartPoint: TrendPoint?
        var latestDiskPoint: DiskPoint?
        var firstDisk: (date: Date, free: UInt64)?
        var diskFit = LineFit()
        func addDuration(until date: Date) {
            guard let (time, pressure) = previous, pressure != .unknown else { return }
            // Sleep and downtime aren't observed intervals.
            guard date.timeIntervalSince(time) <= 90 else { return }
            let seconds = max(0, date.timeIntervalSince(max(time, start)))
            result.observedMinutes += seconds / 60
            if pressure == .warning || pressure == .critical { result.pressuredMinutes += seconds / 60 }
        }
        for row in rows {
            let date = Date(timeIntervalSince1970: row.ts)
            let pressure = Pressure.fromKernel(Int(row.pressure))
            addDuration(until: date)
            previous = (date, pressure)
            guard date >= start else { continue }
            result.sampleCount += 1; result.latestAt = date; result.latestPressure = pressure
            let swap = UInt64(max(0, row.swap))
            if firstSwap == nil { firstSwap = swap }
            result.swapChange = Int64(swap) - Int64(firstSwap ?? swap)
            result.peakSwap = max(result.peakSwap, swap)
            guard let apps = row.apps else { sampleCache = nil; throw HistoryError(detail: "History cache is inconsistent.") }
            result.latestApps = apps
            let chartPoint = TrendPoint(date: date, usedGB: row.used / 1_073_741_824,
                                        swapGB: Double(swap) / 1_073_741_824)
            latestChartPoint = chartPoint
            var diskPoint: DiskPoint?
            if let rawFree = row.diskFree {
                let free = UInt64(max(0, rawFree))
                let purgeable = UInt64(max(0, row.diskPurgeable))
                diskPoint = DiskPoint(date: date, freeGB: Double(free) / 1_073_741_824,
                                      purgeableGB: Double(purgeable) / 1_073_741_824)
                latestDiskPoint = diskPoint
                result.latestDiskFree = free
                result.latestDiskPurgeable = purgeable
                result.latestDiskTotal = UInt64(max(0, row.diskTotal))
                if firstDisk == nil { firstDisk = (date, free) }
                // Hours and GB relative to the first reading keep the sums small.
                diskFit.add(x: date.timeIntervalSince(firstDisk!.date) / 3600,
                            y: (Double(free) - Double(firstDisk!.free)) / 1_073_741_824)
            }
            for app in apps {
                // Updated in place: this loop runs for every app in every sample of the day.
                if let i = trends.index(forKey: app.key) {
                    if trends.values[i].latest.session == app.session, date.timeIntervalSince(trends.values[i].latestAt) <= 120 {
                        trends.values[i].latest = app; trends.values[i].latestAt = date
                        trends.values[i].peak = max(trends.values[i].peak, app.bytes); trends.values[i].count += 1
                    } else {
                        trends.values[i] = AppTrend(name: app.name, first: app, latest: app, firstAt: date, latestAt: date, peak: app.bytes, count: 1)
                    }
                } else {
                    trends[app.key] = AppTrend(name: app.name, first: app, latest: app, firstAt: date, latestAt: date, peak: app.bytes, count: 1)
                }
            }
            // At most 289 chart points for a day, with the final reading included below.
            if date.timeIntervalSince(lastChart) >= 300 {
                result.points.append(chartPoint)
                if let diskPoint { result.diskPoints.append(diskPoint) }
                lastChart = date
            }
        }
        if let latestChartPoint, result.points.last?.date != latestChartPoint.date {
            result.points.append(latestChartPoint)
            if let latestDiskPoint, result.diskPoints.last?.date != latestDiskPoint.date {
                result.diskPoints.append(latestDiskPoint)
            }
        }
        // Free-space shrink rate drives the days-until-full estimate. A line
        // fitted through every reading, over at least `diskRateMinimumSpan`, so
        // one large download doesn't read as a daily rate.
        if let firstDisk, let latestDiskPoint, let free = result.latestDiskFree,
           latestDiskPoint.date.timeIntervalSince(firstDisk.date) >= Self.diskRateMinimumSpan,
           let slope = diskFit.slope {
            let rate = slope == 0 ? 0 : -slope * 24
            result.diskRateGBPerDay = rate
            if rate > 0.01 { result.daysUntilFull = Double(free) / 1_073_741_824 / rate }
        }
        // Don't recommend growth for an app absent from the current snapshot.
        let current = Set(result.latestApps.map(\.key))
        result.appTrends = trends.values.filter { current.contains($0.latest.key) }.sorted { $0.peak > $1.peak }
        result.consumers = (try? loadConsumers()) ?? ConsumerScan()
        // Urgent disk advice comes first; routine memory advice follows.
        result.recommendations = Array((DiskAdvice.recommend(result) + TrendAdvice.recommend(result)).prefix(5))
        if let latest = result.latestAt, now.timeIntervalSince(latest) > 180 {
            result.recommendations = [.init(title: "History hasn't updated recently", detail: "The latest recorded sample is more than three minutes old. Resume history or reopen Headroom to get recommendations for your current workload.")]
        }
        return result
    }

    /// Disk readings must span at least this long before a fill rate is reported.
    public static let diskRateMinimumSpan: TimeInterval = 6 * 3600

    /// Running sums for a least-squares line through (x, y) points.
    private struct LineFit {
        private var n = 0.0, sumX = 0.0, sumY = 0.0, sumXX = 0.0, sumXY = 0.0
        mutating func add(x: Double, y: Double) {
            n += 1; sumX += x; sumY += y; sumXX += x * x; sumXY += x * y
        }
        /// nil until the points span more than one x.
        var slope: Double? {
            let spread = n * sumXX - sumX * sumX
            return spread > 0 ? (n * sumXY - sumX * sumY) / spread : nil
        }
    }

    public func loadConsumers() throws -> ConsumerScan {
        try syncWithOtherWriters()
        if let consumerCache { return consumerCache }
        var scan = ConsumerScan()
        let stmt = try statement("SELECT path, name, bytes, prev_bytes, scanned_at, partial FROM consumer_sizes ORDER BY bytes DESC")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let previous = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : UInt64(max(0, sqlite3_column_double(stmt, 3)))
            let scannedAt = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            scan.items.append(DiskConsumer(path: text(stmt, 0), name: text(stmt, 1),
                                           bytes: UInt64(max(0, sqlite3_column_double(stmt, 2))),
                                           previousBytes: previous, scannedAt: scannedAt,
                                           partial: sqlite3_column_int(stmt, 5) != 0))
        }
        let meta = try statement("SELECT key, value FROM consumer_meta")
        defer { sqlite3_finalize(meta) }
        while sqlite3_step(meta) == SQLITE_ROW {
            switch text(meta, 0) {
            case "last_scan_at": scan.scannedAt = Date(timeIntervalSince1970: sqlite3_column_double(meta, 1))
            case "local_snapshots": scan.localSnapshots = Int(sqlite3_column_double(meta, 1))
            default: break
            }
        }
        consumerCache = scan
        return scan
    }

    /// Replaces the consumer table, keeping the previous scan's sizes for
    /// growth deltas. A partial size isn't kept: next to a complete one it
    /// would read as growth.
    public func saveConsumers(_ items: [DiskConsumer], localSnapshots: Int, at date: Date = Date()) throws {
        let previous = Dictionary(try loadConsumers().items.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        // Reload after the swap (or a failed one); the next record() also rewrites the report.
        defer { consumerCache = nil; lastLogAt = nil }
        try execute("BEGIN")
        do {
            try execute("DELETE FROM consumer_sizes")
            for item in items {
                let prev = previous[item.path].flatMap { $0.partial ? nil : $0 }
                try execute("INSERT INTO consumer_sizes VALUES (?, ?, ?, ?, ?, ?, ?)",
                            [.text(item.path), .text(item.name), .number(Double(item.bytes)),
                             prev.map { .number(Double($0.bytes)) } ?? .null,
                             .number(date.timeIntervalSince1970),
                             prev?.scannedAt.map { .number($0.timeIntervalSince1970) } ?? .null,
                             .number(item.partial ? 1 : 0)])
            }
            try execute("INSERT OR REPLACE INTO consumer_meta VALUES ('last_scan_at', ?)", [.number(date.timeIntervalSince1970)])
            try execute("INSERT OR REPLACE INTO consumer_meta VALUES ('local_snapshots', ?)", [.number(Double(localSnapshots))])
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Same columns, in the same order, as schema 1 so older builds' positional
    /// INSERTs still fit; only the key moved from `id` (kind:sessionId, which
    /// two transcripts can share) to the transcript path the scanner keys by.
    private static let agentSessionColumns = "id TEXT, kind TEXT, session_id TEXT, project_dir TEXT, pid INTEGER, started_at REAL, last_event_at REAL, file_path TEXT PRIMARY KEY, file_offset INTEGER, models_json TEXT, tokens_json TEXT, tools_json TEXT, cost_usd REAL, unpriced_tokens INTEGER, health TEXT"

    /// Schema 1 → 2: rebuild agent_sessions keyed by file_path, keeping the
    /// most recently active row per file. Checks the live key rather than
    /// user_version, because older builds reset user_version to 1.
    private func migrateAgentSessions() throws {
        let info = try statement("PRAGMA table_info(agent_sessions)")
        var keyedByPath = false
        while sqlite3_step(info) == SQLITE_ROW {
            if text(info, 1) == "file_path" && sqlite3_column_int(info, 5) > 0 { keyedByPath = true }
        }
        sqlite3_finalize(info)
        guard !keyedByPath else { return }
        let columns = "id, kind, session_id, project_dir, pid, started_at, last_event_at, file_path, file_offset, models_json, tokens_json, tools_json, cost_usd, unpriced_tokens, health"
        try agentTransaction {
            try execute("DROP TABLE IF EXISTS agent_sessions_v2")
            try execute("CREATE TABLE agent_sessions_v2 (\(Self.agentSessionColumns))")
            // NULLs sort last descending, so a dated row wins its file_path.
            try execute("INSERT OR IGNORE INTO agent_sessions_v2 (\(columns)) SELECT \(columns) FROM agent_sessions ORDER BY last_event_at DESC")
            try execute("DROP TABLE agent_sessions")
            try execute("ALTER TABLE agent_sessions_v2 RENAME TO agent_sessions")
        }
    }

    private func agentTransaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    /// Replaces the agent session table wholesale — scans own the full list.
    public func saveAgentSessions(_ sessions: [AgentSession], offsets: [String: Int64] = [:]) throws {
        try agentTransaction { try writeAgentSessions(sessions, offsets: offsets) }
    }

    /// History stops writing below this much free space (512 MB).
    public static let minimumFreeBytes: UInt64 = 536_870_912
    static func diskTooFull(_ disk: DiskSpace?) -> Bool {
        guard let disk, disk.valid else { return false }
        return disk.free < minimumFreeBytes
    }

    /// Persists one scan's sessions, offsets/identities and newly parsed
    /// usage in a single transaction. On throw nothing changed: the caller
    /// must keep its previous sessions/offsets/identities and not merge the
    /// usage, so the next scan re-reads the same bytes and counts them once.
    /// A nearly full disk (`disk` below `minimumFreeBytes`) throws without
    /// writing, exactly like a failed commit — the bytes are re-read and
    /// counted once space returns, rather than parsed now and never saved.
    public func commitAgentScan(sessions: [AgentSession], offsets: [String: Int64],
                                identities: [String: AgentFileID], usage: [HourBurn],
                                disk: DiskSpace? = nil) throws {
        if Self.diskTooFull(disk) {
            throw HistoryError(detail: "Less than 512 MB free on disk; agent usage will be saved once space frees up.")
        }
        try agentTransaction {
            try writeAgentSessions(sessions, offsets: offsets)
            try writeScanOffsets(offsets, identities: identities)
            try writeAgentUsage(usage)
        }
    }

    private func writeAgentSessions(_ sessions: [AgentSession], offsets: [String: Int64]) throws {
        try execute("DELETE FROM agent_sessions")
        for session in sessions {
            let models = String(decoding: try encoder.encode(session.models.sorted()), as: UTF8.self)
            let tokens = String(decoding: try encoder.encode(session.tokens), as: UTF8.self)
            let tools = String(decoding: try encoder.encode(session.tools), as: UTF8.self)
            try execute("INSERT OR REPLACE INTO agent_sessions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                        [.text(session.id), .text(session.kind.rawValue), .text(session.sessionId),
                         .text(session.projectDir),
                         session.pid.map { .number(Double($0)) } ?? .null,
                         session.startedAt.map { .number($0.timeIntervalSince1970) } ?? .null,
                         session.lastEventAt.map { .number($0.timeIntervalSince1970) } ?? .null,
                         .text(session.filePath), .number(Double(offsets[session.filePath] ?? 0)),
                         .text(models), .text(tokens), .text(tools),
                         session.costUSD.map { .number($0) } ?? .null,
                         .number(Double(session.unpricedTokens)), .text(session.health.rawValue)])
        }
    }

    public func loadAgentSessions() throws -> [AgentSession] {
        let stmt = try statement("SELECT kind, session_id, project_dir, pid, started_at, last_event_at, file_path, models_json, tokens_json, tools_json, cost_usd, unpriced_tokens, health FROM agent_sessions")
        defer { sqlite3_finalize(stmt) }
        var sessions: [AgentSession] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let kind = AgentKind(rawValue: text(stmt, 0)) else { continue }
            var session = AgentSession(kind: kind, sessionId: text(stmt, 1),
                                       projectDir: text(stmt, 2), filePath: text(stmt, 6))
            session.pid = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int32(sqlite3_column_int(stmt, 3))
            session.startedAt = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            session.lastEventAt = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            session.models = Set((try? decoder.decode([String].self, from: Data(text(stmt, 7).utf8))) ?? [])
            session.tokens = (try? decoder.decode(TokenUsage.self, from: Data(text(stmt, 8).utf8))) ?? TokenUsage()
            session.tools = (try? decoder.decode([String: Int].self, from: Data(text(stmt, 9).utf8))) ?? [:]
            session.costUSD = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10)
            session.unpricedTokens = sqlite3_column_int64(stmt, 11)
            session.health = SessionHealth(rawValue: text(stmt, 12)) ?? .ended
            sessions.append(session)
        }
        return sessions
    }

    /// File offsets for incremental transcript reads, stored as one JSON blob;
    /// identities (when given) go in a sibling row older builds ignore.
    public func saveScanOffsets(_ offsets: [String: Int64], identities: [String: AgentFileID]? = nil) throws {
        try writeScanOffsets(offsets, identities: identities)
    }

    private func writeScanOffsets(_ offsets: [String: Int64], identities: [String: AgentFileID]?) throws {
        let json = String(decoding: try encoder.encode(offsets), as: UTF8.self)
        try execute("INSERT OR REPLACE INTO agent_scan_meta VALUES ('offsets', ?)", [.text(json)])
        if let identities {
            let ids = String(decoding: try encoder.encode(identities), as: UTF8.self)
            try execute("INSERT OR REPLACE INTO agent_scan_meta VALUES ('identities', ?)", [.text(ids)])
        }
    }

    public func loadScanOffsets() throws -> [String: Int64] {
        try loadScanMeta("offsets", as: [String: Int64].self) ?? [:]
    }

    /// Empty for databases written before identities were tracked; the
    /// scanner then only detects replacement once a file is shorter.
    public func loadScanIdentities() throws -> [String: AgentFileID] {
        try loadScanMeta("identities", as: [String: AgentFileID].self) ?? [:]
    }

    private func loadScanMeta<T: Decodable>(_ key: String, as type: T.Type) throws -> T? {
        let stmt = try statement("SELECT value FROM agent_scan_meta WHERE key = ?", [.text(key)])
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try? decoder.decode(T.self, from: Data(text(stmt, 0).utf8))
    }

    /// Accumulates a scan's partial hourly buckets — each scan only carries
    /// newly parsed usage, so same-(hour, kind) rows add rather than replace.
    public func recordAgentUsage(_ burn: [HourBurn]) throws {
        guard !burn.isEmpty else { return }
        try agentTransaction { try writeAgentUsage(burn) }
    }

    private func writeAgentUsage(_ burn: [HourBurn]) throws {
        guard !burn.isEmpty else { return }
        for bucket in burn {
            for kind in Set(bucket.tokens.keys).union(bucket.cost.keys) {
                try execute("""
                    INSERT INTO agent_usage (hour, kind, tokens, cost_usd) VALUES (?, ?, ?, ?)
                    ON CONFLICT (hour, kind) DO UPDATE SET tokens = tokens + excluded.tokens, cost_usd = cost_usd + excluded.cost_usd
                    """,
                    [.number(bucket.hour.timeIntervalSince1970), .text(kind.rawValue),
                     .integer(bucket.tokens[kind] ?? 0), .number(bucket.cost[kind] ?? 0)])
            }
        }
        // Retention matches the samples window; readers only need 48h. Measured
        // from the newest hour written (never later than the clock), so the
        // rows just added are never the ones removed; open() applies the limit
        // against the clock.
        let newest = min(burn.map(\.hour).max() ?? Date(), Date())
        try execute("DELETE FROM agent_usage WHERE hour < ?", [.number(newest.addingTimeInterval(-Self.retention).timeIntervalSince1970)])
    }

    /// Raw SQL for tests (fault injection, legacy-schema fixtures); returns
    /// any result rows as text.
    @discardableResult
    func executeForTesting(_ sql: String) throws -> [[String]] {
        let stmt = try statement(sql); defer { sqlite3_finalize(stmt) }
        var rows: [[String]] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(stmt)).map { text(stmt, $0) })
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw error() }
        return rows
    }

    /// Hourly burn at or after `since`, ascending. `since` is truncated to
    /// its containing hour so a partially-elapsed boundary bucket is kept.
    /// Hours without usage are absent; kinds with no priced cost don't
    /// appear in `cost`.
    public func loadAgentUsage(since: Date) throws -> [HourBurn] {
        let cutoff = (since.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        let stmt = try statement("SELECT hour, kind, tokens, cost_usd FROM agent_usage WHERE hour >= ? ORDER BY hour",
                                 [.number(cutoff)])
        defer { sqlite3_finalize(stmt) }
        var burn: [HourBurn] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hour = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
            guard let kind = AgentKind(rawValue: text(stmt, 1)) else { continue }
            // ORDER BY hour keeps one bucket's rows contiguous.
            if burn.last?.hour != hour { burn.append(HourBurn(hour: hour)) }
            let tokens = sqlite3_column_int64(stmt, 2)
            if tokens > 0 { burn[burn.count - 1].tokens[kind] = tokens }
            let cost = sqlite3_column_double(stmt, 3)
            if cost > 0 { burn[burn.count - 1].cost[kind] = cost }
        }
        return burn
    }

    public func writeLog(summary: TrendSummary, now: Date = Date()) throws {
        let dateFormatter = ISO8601DateFormatter()
        var lines = ["# Headroom observations", "", "Updated \(dateFormatter.string(from: now)). Times are UTC unless noted.", "",
                     "Local history, retained for 30 days. Samples are normally one minute apart; pressure changes may add a sample. App readings include the helpers Headroom can link to an app and can overlap in shared memory.", "",
                     "## Last 24 hours", "",
                     "- \(summary.sampleCount) samples; \(Int(summary.observedMinutes.rounded())) minutes actually observed.",
                     "- Elevated or critical pressure for \(Int(summary.pressuredMinutes.rounded())) observed minutes.",
                     "- Peak swap: \(MemoryFormat.string(summary.peakSwap)).",
                     "- Latest pressure: \(summary.latestPressure.title).", "", "## Recommendations", ""]
        for advice in summary.recommendations { lines += ["### \(advice.title)", "", advice.detail, ""] }
        if let free = summary.latestDiskFree, let total = summary.latestDiskTotal, total > 0 {
            lines += ["## Storage", ""]
            let used = total > free ? total - free : 0
            let purgeText = (summary.latestDiskPurgeable ?? 0) > 0 ? " · \(MemoryFormat.string(summary.latestDiskPurgeable!)) purgeable" : ""
            lines.append("- \(MemoryFormat.string(free)) free of \(MemoryFormat.string(total)) · \(Int(Double(used) / Double(total) * 100))% full\(purgeText).")
            if let rate = summary.diskRateGBPerDay, rate > 0.1 {
                var trend = "- Free space shrank by about \(MemoryFormat.perDay(gb: rate)) across the recorded window."
                if let days = summary.daysUntilFull { trend += " At that pace it runs out in about \(Int(days.rounded(.up))) day(s)." }
                lines.append(trend)
            } else if summary.diskRateGBPerDay != nil {
                lines.append("- Free space was flat or grew across the recorded window.")
            }
            let scan = summary.consumers
            if !scan.items.isEmpty {
                lines += ["", "### Largest consumers\(scan.scannedAt.map { " — scanned \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")", "",
                          "| Location | Size | Change |", "| --- | ---: | ---: |"]
                for item in scan.items.prefix(12) {
                    let change = item.delta.map { $0 > 0 ? "+\(MemoryFormat.string(UInt64($0)))" : ($0 < 0 ? "-\(MemoryFormat.string(UInt64(-$0)))" : "—") } ?? "first scan"
                    lines.append("| \(escape(item.name)) | \(MemoryFormat.string(item.bytes))\(item.partial ? " · partial" : "") | \(change) |")
                }
                let other = used > scan.totalBytes ? used - scan.totalBytes : 0
                if other > 0 { lines.append("| System & other volumes | \(MemoryFormat.string(other)) | — |") }
                if scan.localSnapshots > 0 { lines.append("| Time Machine local snapshots | system-managed | \(scan.localSnapshots) |") }
            } else {
                lines += ["", "No consumer scan yet — use the storage view's Scan button for a sized breakdown.", ""]
            }
            lines.append("")
        }
        lines += ["## Apps in the latest sample", "", "| App | Footprint | Reading |", "| --- | ---: | --- |"]
        for app in summary.latestApps.sorted(by: { $0.bytes > $1.bytes }) {
            lines.append("| \(escape(app.name)) | \(MemoryFormat.string(app.bytes)) | \(app.partial ? "Partial" : "Measured") |")
        }
        lines += ["", "## Daily readings", "", "Local calendar dates. Pressure percentages count samples, not elapsed time.", "",
                  "| Date | Samples | Elevated/critical samples | Peak swap |", "| --- | ---: | ---: | ---: |"]
        let daily = try statement("SELECT date(ts, 'unixepoch', 'localtime'), count(*), sum(CASE WHEN pressure IN (2,4) THEN 1 ELSE 0 END), max(swap) FROM samples GROUP BY date(ts, 'unixepoch', 'localtime') ORDER BY 1 DESC")
        defer { sqlite3_finalize(daily) }
        while sqlite3_step(daily) == SQLITE_ROW {
            let count = sqlite3_column_int(daily, 1)
            let high = sqlite3_column_int(daily, 2)
            let percent = count > 0 ? Int(Double(high) / Double(count) * 100) : 0
            lines.append("| \(text(daily, 0)) | \(count) | \(high) / \(count) · \(percent)% | \(MemoryFormat.string(UInt64(max(0, sqlite3_column_double(daily, 3))))) |")
        }
        lines += ["", "## Recent events", "", "Quit requests and observed outcomes are logged separately. Memory changes after a quit don't prove causation.", ""]
        let events = try statement("SELECT ts, kind, app, detail FROM events ORDER BY ts DESC LIMIT 20")
        defer { sqlite3_finalize(events) }
        while sqlite3_step(events) == SQLITE_ROW {
            let time = dateFormatter.string(from: Date(timeIntervalSince1970: sqlite3_column_double(events, 0)))
            lines.append("- \(time) · \(escape(text(events, 1))) · \(escape(text(events, 2))) · \(escape(text(events, 3)))")
        }
        lines += ["", "Reports are generated from measured values, without an external AI service. Gaps longer than 90 seconds are excluded from observed-time estimates.", ""]
        try lines.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
        lastLogAt = now
    }
    private func escape(_ value: String) -> String { value.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ") }

    /// Keeps a consistent snapshot (including committed WAL rows) and the old report,
    /// then clears the active tables without replacing the database under other readers.
    public func archive(at date: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let name = "\(Int(date.timeIntervalSince1970))-\(UUID().uuidString.prefix(6))"
        let archives = directory.appendingPathComponent("Archives", isDirectory: true)
        let archive = archives.appendingPathComponent(name, isDirectory: true)
        let staging = archives.appendingPathComponent(".staging-\(name)", isDirectory: true)
        guard let db else { throw error() }
        do { try execute("BEGIN IMMEDIATE") } catch {
            let status = sqlite3_errcode(db) & 0xff
            if status == SQLITE_BUSY || status == SQLITE_LOCKED {
                throw HistoryError(detail: "History is in use. Let the other operation finish, then try archiving again.")
            }
            throw error
        }
        defer { try? fm.removeItem(at: staging) }

        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try snapshotHistory(to: staging.appendingPathComponent(Self.databaseName))
            if fm.fileExists(atPath: logURL.path) {
                try fm.copyItem(at: logURL, to: staging.appendingPathComponent("log.md"))
            }
            for table in ["samples", "events", "consumer_sizes", "consumer_meta", "agent_sessions", "agent_scan_meta", "agent_usage"] {
                try execute("DELETE FROM \(table)")
            }
            // Publish the complete snapshot before committing the reset. An interruption
            // may leave an extra archive, but never an empty live DB without a backup.
            try fm.moveItem(at: staging, to: archive)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        sampleCache = nil; consumerCache = nil; dataVersion = nil
        lastLogAt = nil
        do { try writeLog(summary: TrendSummary(), now: date) } catch {
            throw HistoryError(detail: "History was archived, but the new report couldn't be written: \(error.localizedDescription)")
        }
        return archive
    }

    /// The live writer holds BEGIN IMMEDIATE; a separate reader sees the latest
    /// committed state and can back it up without changing the live WAL.
    private func snapshotHistory(to url: URL) throws {
        var source: OpaquePointer?
        var destination: OpaquePointer?
        defer { sqlite3_close(source); sqlite3_close(destination) }
        func failure(_ db: OpaquePointer?) -> HistoryError {
            HistoryError(detail: "Couldn't save the history archive: \(String(cString: sqlite3_errmsg(db))).", code: sqlite3_errcode(db))
        }
        guard sqlite3_open_v2(directory.appendingPathComponent(Self.databaseName).path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw failure(source)
        }
        guard sqlite3_open_v2(url.path, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            throw failure(destination)
        }
        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else { throw failure(destination) }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw failure(destination) }
        // The copy inherits the WAL header. Make it a standalone, read-only-openable file.
        var journal: OpaquePointer?
        let prepared = sqlite3_prepare_v2(destination, "PRAGMA journal_mode=DELETE", -1, &journal, nil)
        defer { sqlite3_finalize(journal) }
        guard prepared == SQLITE_OK, sqlite3_step(journal) == SQLITE_ROW,
              let mode = sqlite3_column_text(journal, 0), String(cString: mode) == "delete",
              sqlite3_step(journal) == SQLITE_DONE else { throw failure(destination) }
    }

    // MARK: Summary window cache
    //
    // The store is long-lived and queue-confined, so summary() keeps the decoded
    // samples of its trailing window and only reads rows newer than the last call.

    /// A samples row as summary() reads it. `apps` is nil for boundary pre-roll
    /// rows, which summary() never decodes.
    private struct SampleRow {
        let ts: Double
        let used: Double
        let swap: Double
        let pressure: Int32
        let apps: [ObservedApp]?
        let diskFree: Double?
        let diskPurgeable: Double
        let diskTotal: Double
    }
    /// Holds exactly the samples rows with `lo <= ts <= hi`, ascending.
    private struct SampleCache {
        var lo: Double
        var hi: Double
        var rows: [SampleRow]
    }

    /// Another connection (a CLI run, a second instance) changed the database.
    private func syncWithOtherWriters() throws {
        let stmt = try statement("PRAGMA data_version"); defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw error() }
        let version = sqlite3_column_int64(stmt, 0)
        if version != dataVersion { sampleCache = nil; consumerCache = nil; dataVersion = version }
    }

    /// Rows with `lo <= ts <= hi`, ascending, apps decoded for every row at or after `start`.
    private func windowRows(from lo: Double, through hi: Double, start: Date) throws -> ArraySlice<SampleRow> {
        try syncWithOtherWriters()
        if var cache = sampleCache, lo >= cache.lo {
            sampleCache = nil
            if let first = cache.rows.firstIndex(where: { $0.ts >= lo }) { cache.rows.removeFirst(first) } else { cache.rows.removeAll() }
            cache.lo = lo
            if hi > cache.hi {
                try fetchSamples("ts > ? AND ts <= ?", [.number(cache.hi), .number(hi)], start: start, into: &cache.rows)
                cache.hi = hi
            }
            let end = (cache.rows.lastIndex { $0.ts <= hi } ?? -1) + 1
            // A row that was pre-roll for an earlier call can't be inside this window
            // while time only moves forward; fall back to a full read if it is.
            if cache.rows[..<end].allSatisfy({ $0.apps != nil || Date(timeIntervalSince1970: $0.ts) < start }) {
                sampleCache = cache
                return cache.rows[..<end]
            }
        }
        sampleCache = nil
        var rows: [SampleRow] = []
        try fetchSamples("ts >= ? AND ts <= ?", [.number(lo), .number(hi)], start: start, into: &rows)
        sampleCache = SampleCache(lo: lo, hi: hi, rows: rows)
        return rows[...]
    }

    private func fetchSamples(_ condition: String, _ values: [SQLValue], start: Date, into rows: inout [SampleRow]) throws {
        let stmt = try statement("SELECT ts, used, swap, pressure, apps, disk_free, disk_purgeable, disk_total FROM samples WHERE \(condition) ORDER BY ts", values)
        defer { sqlite3_finalize(stmt) }
        while true {
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw error() }
            let ts = sqlite3_column_double(stmt, 0)
            var apps: [ObservedApp]?
            if Date(timeIntervalSince1970: ts) >= start {
                apps = try decoder.decode([ObservedApp].self, from: Data(text(stmt, 4).utf8))
                if let previous = rows.last?.apps { apps = Self.sharingStrings(apps!, with: previous) }
            }
            rows.append(SampleRow(ts: ts, used: sqlite3_column_double(stmt, 1), swap: sqlite3_column_double(stmt, 2),
                                  pressure: sqlite3_column_int(stmt, 3), apps: apps,
                                  diskFree: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5),
                                  diskPurgeable: sqlite3_column_double(stmt, 6), diskTotal: sqlite3_column_double(stmt, 7)))
        }
    }

    /// Consecutive samples repeat the same keys, names, and sessions; reuse the
    /// previous row's string storage so a day of rows stays small in memory.
    private static func sharingStrings(_ apps: [ObservedApp], with previous: [ObservedApp]) -> [ObservedApp] {
        let index = Dictionary(previous.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
        return apps.map { app in
            guard let old = index[app.key], same(old.key, app.key) else { return app }
            return ObservedApp(key: old.key, name: same(old.name, app.name) ? old.name : app.name,
                               session: same(old.session, app.session) ? old.session : app.session,
                               bytes: app.bytes, partial: app.partial)
        }
    }
}
