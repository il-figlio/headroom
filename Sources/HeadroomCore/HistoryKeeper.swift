import Foundation

/// Opens history and keeps it usable: when SQLite reports that the database
/// is damaged, the files are moved aside (never deleted) and a new database
/// takes over. Any other error is passed on and leaves the files alone.
/// Confined to the monitor's utility queue, like the store.
public final class HistoryKeeper {
    private let directory: URL
    private var store: HistoryStore?
    /// Called after a damaged database was moved, with the folder it is in now.
    public var movedAside: ((URL) -> Void)?

    public init(directory: URL = HistoryStore.defaultDirectory) { self.directory = directory }

    /// The store, if it is open already.
    public var current: HistoryStore? { store }

    public func open(now: Date = Date()) throws -> HistoryStore {
        if let store { return store }
        do {
            let opened = try HistoryStore(directory: directory, now: now)
            store = opened
            return opened
        } catch where HistoryStore.isDamage(error) {
            return try replace(now: now)
        }
    }

    /// Runs `body`, and runs it once more on the new database if the old one
    /// turned out to be damaged. A failed statement or transaction left
    /// nothing in the new one, so nothing is written twice.
    @discardableResult
    public func use<T>(now: Date = Date(), _ body: (HistoryStore) throws -> T) throws -> T {
        let opened = try open(now: now)
        do { return try body(opened) } catch {
            guard try recover(from: error, now: now) else { throw error }
            return try body(open(now: now))
        }
    }

    /// Archives the active history. A damaged one can't be copied; it is
    /// moved aside instead, which also starts a fresh baseline.
    public func archive(now: Date = Date()) throws {
        let opened = try open(now: now)
        do { _ = try opened.archive(at: now) } catch {
            guard try recover(from: error, now: now) else { throw error }
        }
    }

    /// False when `error` isn't damage.
    private func recover(from error: Error, now: Date) throws -> Bool {
        guard HistoryStore.isDamage(error), let damaged = store else { return false }
        damaged.leaveFilesAsTheyAre()
        store = nil
        // Only the file this store had open is known to be damaged. Another
        // copy may have replaced it already, and that one stays.
        if let opened = damaged.openedFile, HistoryStore.databaseFile(in: directory)?.sameFile(as: opened) != true {
            _ = try open(now: now)
        } else {
            _ = try replace(now: now)
        }
        return true
    }

    private func replace(now: Date) throws -> HistoryStore {
        let folder = try HistoryStore.setAsideDatabase(in: directory, at: now)
        movedAside?(folder)
        let fresh = try HistoryStore(directory: directory, now: now)
        store = fresh
        try? fresh.event(kind: "history-restarted", app: "Headroom",
                         detail: "The database was damaged. It was kept in Damaged/\(folder.lastPathComponent).", at: now)
        return fresh
    }
}
