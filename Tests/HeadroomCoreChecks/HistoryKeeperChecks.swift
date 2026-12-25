import CSQLite
import Foundation
import Testing
@testable import HeadroomCore

/// Recovery from a damaged history database, on synthetic files only: the
/// damaged files are kept, a new database takes over, and nothing short of
/// damage moves anything.
@Suite struct HistoryKeeperChecks {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fm = FileManager.default

    func directory() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("headroom-keeper-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func damagedFolders(_ dir: URL) -> [URL] {
        (try? fm.contentsOfDirectory(at: dir.appendingPathComponent("Damaged"), includingPropertiesForKeys: nil)) ?? []
    }
    func addEvent(_ store: HistoryStore) throws { try store.event(kind: "fixture", app: "A", detail: "x", at: now) }
    func events(_ store: HistoryStore) throws -> [String] {
        try store.executeForTesting("SELECT kind FROM events ORDER BY rowid").compactMap(\.first)
    }

    @Test func damagedDatabaseIsKeptAndReplaced() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        let contents = ["history.sqlite": Data(repeating: 0x41, count: 8192), "history.sqlite-wal": Data("wal".utf8)]
        // SQLite rewrites this one whenever it opens; it is an index, not data.
        try Data("shm".utf8).write(to: dir.appendingPathComponent("history.sqlite-shm"))
        for (name, data) in contents { try data.write(to: dir.appendingPathComponent(name)) }
        #expect(throws: (any Error).self) { try HistoryStore(directory: dir, now: now) }
        for (name, data) in contents { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == data, "\(name): opening alone changes nothing") }

        let keeper = HistoryKeeper(directory: dir)
        var told: [URL] = []
        keeper.movedAside = { told.append($0) }
        try keeper.use(now: now, addEvent)
        #expect(try events(keeper.open(now: now)) == ["history-restarted", "fixture"])
        let kept = try #require(damagedFolders(dir).first)
        #expect(told.map(\.lastPathComponent) == [kept.lastPathComponent])
        for (name, data) in contents { #expect(try Data(contentsOf: kept.appendingPathComponent(name)) == data, "\(name)") }

        #expect(fm.fileExists(atPath: kept.appendingPathComponent("history.sqlite-shm").path))

        // The new one is a normal database: a relaunch opens it and moves nothing.
        let next = HistoryKeeper(directory: dir)
        #expect(try events(next.open(now: now)) == ["history-restarted", "fixture"])
        #expect(damagedFolders(dir).count == 1)
    }

    /// Damage that shows only once the database is in use.
    @Test func damageFoundWhileRunningIsRecoveredAndTheWorkIsRepeated() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        do {
            let store = try HistoryStore(directory: dir, now: now)
            for _ in 0..<2000 { try addEvent(store) }
        }
        // Keep the header and schema page, ruin the rest.
        let file = dir.appendingPathComponent("history.sqlite")
        var data = try Data(contentsOf: file)
        try #require(data.count > 65536)
        data.replaceSubrange(4096..., with: Data(repeating: 0x5A, count: data.count - 4096))
        try data.write(to: file)
        let keeper = HistoryKeeper(directory: dir)
        try keeper.use(now: now, addEvent)
        #expect(try events(keeper.open(now: now)) == ["history-restarted", "fixture"])
        #expect(try Data(contentsOf: #require(damagedFolders(dir).first).appendingPathComponent("history.sqlite")) == data)
    }

    @Test func aBusyDatabaseStaysWhereItIs() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        let keeper = HistoryKeeper(directory: dir)
        try keeper.use(now: now, addEvent)
        var other: OpaquePointer?
        try #require(sqlite3_open(dir.appendingPathComponent("history.sqlite").path, &other) == SQLITE_OK)
        defer { sqlite3_close(other) }
        try #require(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        #expect(throws: (any Error).self) { try keeper.use(now: now, addEvent) }
        try #require(sqlite3_exec(other, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        try keeper.use(now: now, addEvent)
        #expect(try events(keeper.open(now: now)) == ["fixture", "fixture"])
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("Damaged").path))
    }

    @Test func anUnreadableDatabaseStaysWhereItIs() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history.sqlite")
        do { try addEvent(HistoryStore(directory: dir, now: now)) }
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let keeper = HistoryKeeper(directory: dir)
        #expect(throws: (any Error).self) { try keeper.open(now: now) }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("Damaged").path))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try events(keeper.open(now: now)) == ["fixture"])
    }

    /// If the files can't be moved, the damaged database isn't replaced either.
    @Test func aFailedMoveLeavesEverythingInPlace() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("history.sqlite")
        try Data(repeating: 0x41, count: 8192).write(to: file)
        try Data("in the way".utf8).write(to: dir.appendingPathComponent("Damaged"))
        #expect(throws: (any Error).self) { try HistoryKeeper(directory: dir).open(now: now) }
        #expect(try Data(contentsOf: file) == Data(repeating: 0x41, count: 8192))
    }

    /// A spike shorter than the sample interval leaves both of its changes,
    /// and the next sample doesn't repeat them.
    @Test func shortPressureSpikeIsSavedOnce() throws {
        let dir = try directory(); defer { try? fm.removeItem(at: dir) }
        let store = try HistoryStore(directory: dir, now: now)
        func memory(_ pressure: Pressure) -> SystemMemory { .init(total: 16 << 30, used: 8 << 30, compressed: 0, swap: 0, pressure: pressure, valid: true) }
        let disk = DiskSpace(total: 500_000_000_000, free: 100_000_000_000, purgeable: 0, valid: true)
        _ = try store.record(memory: memory(.normal), apps: [], disk: disk, at: now)
        try store.notePressure(.critical, disk: disk, at: now.addingTimeInterval(3))
        try store.notePressure(.critical, disk: disk, at: now.addingTimeInterval(4))
        try store.notePressure(.normal, disk: disk, at: now.addingTimeInterval(6))
        _ = try store.record(memory: memory(.normal), apps: [], disk: disk, at: now.addingTimeInterval(60))
        #expect(try store.executeForTesting("SELECT detail FROM events ORDER BY rowid") == [["Normal → Critical"], ["Critical → Normal"]])
        let full = DiskSpace(total: 500_000_000_000, free: 100_000_000, purgeable: 0, valid: true)
        try store.notePressure(.warning, disk: full, at: now.addingTimeInterval(70))
        #expect(try store.executeForTesting("SELECT count(*) FROM events") == [["2"]], "nothing is written on a full disk")
    }
}
