import Foundation
import Testing
@testable import HeadroomCore

/// Offset/rotation/persistence checks for AgentScanner against synthetic
/// generic transcripts in throwaway temp directories. `now` sits just after
/// the fixtures' 2026-11-24 stamps: sessions quiet for 30 days are dropped.
private let now = Date(timeIntervalSince1970: 1_795_521_600) // 2026-11-24T12:00:00Z
/// 7 + 3 tokens per line.
private let usageLine = Data((#"{"type":"assistant","timestamp":"2026-11-24T10:00:00Z","model":"m","usage":{"input_tokens":7,"output_tokens":3}}"# + "\n").utf8)

/// The same usage in 16 KB, so files of many megabytes stay quick to parse.
private let wideLine = Data((#"{"type":"assistant","timestamp":"2026-11-24T10:00:00Z","model":"m","pad":""# + String(repeating: "x", count: 16_000)
    + #"","usage":{"input_tokens":7,"output_tokens":3}}"# + "\n").utf8)

private func tempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("headroom-agent-checks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func append(_ url: URL, _ data: Data) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

private func tokens(_ usage: [HourBurn]) -> Int64 {
    usage.reduce(0) { $0 + $1.tokens.values.reduce(0, +) }
}

private func scanner(_ root: URL) -> AgentScanner {
    AgentScanner(providers: [GenericProvider()], roots: [(.other, root.path)])
}

/// Carries scan state forward the way the monitor does, summing burn.
private struct Chain {
    var sessions: [AgentSession] = []
    var offsets: [String: Int64] = [:]
    var identities: [String: AgentFileID] = [:]
    var burn: Int64 = 0
    var sessionTokens: Int64 { sessions.reduce(0) { $0 + $1.tokens.total } }

    @discardableResult
    mutating func scan(_ scanner: AgentScanner) -> AgentScanResult {
        let result = scanner.scan(now: now, previousSessions: sessions, offsets: offsets,
                                  identities: identities, processes: [])
        sessions = result.sessions; offsets = result.offsets; identities = result.identities
        burn += tokens(result.usage)
        return result
    }
}

@Test(arguments: [1, 48, 112])
func agentScanResumesALineSplitAcrossScans(split: Int) throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("b.jsonl")
    try usageLine.prefix(split).write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    try append(file, usageLine.dropFirst(split))
    chain.scan(scan)
    #expect(chain.burn == 10)
    #expect(chain.sessionTokens == 10)
    #expect(chain.offsets[file.path] == Int64(usageLine.count))
}

@Test func agentScanAcceptsUnterminatedCompleteLineOnce() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("c.jsonl")
    try usageLine.dropLast().write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    #expect(chain.burn == 10)
    try append(file, Data("\n".utf8) + usageLine)
    chain.scan(scan)
    #expect(chain.burn == 20)
    #expect(chain.sessionTokens == 20)
}

@Test func agentScanResumesPartialLineAcrossRestart() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    let file = root.appendingPathComponent("d.jsonl")
    try usageLine.prefix(48).write(to: file)
    let first = scanner(root).scan(now: now, processes: [])
    try HistoryStore(directory: history, now: now).commitAgentScan(sessions: first.sessions, offsets: first.offsets,
                                                         identities: first.identities, usage: first.usage)
    try append(file, usageLine.dropFirst(48))

    let store = try HistoryStore(directory: history, now: now)
    let second = scanner(root).scan(now: now, previousSessions: try store.loadAgentSessions(),
                                    offsets: try store.loadScanOffsets(),
                                    identities: try store.loadScanIdentities(), processes: [])
    #expect(tokens(first.usage) + tokens(second.usage) == 10)
    #expect(second.sessions.first?.tokens.total == 10)
}

@Test func agentScanRetriesUnreadableFile() throws {
    guard getuid() != 0 else { return } // root ignores permissions
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("e.jsonl")
    try usageLine.write(to: file)
    chmod(file.path, 0o000)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    #expect(chain.offsets[file.path] == nil)
    chmod(file.path, 0o644)
    chain.scan(scan)
    #expect(chain.burn == 10)
    #expect(chain.sessionTokens == 10)
}

@Test func agentScanRestartsTruncatedFileAndCountsRegrowth() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("g.jsonl")
    try usageLine.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 0)
    try handle.close()
    try append(file, usageLine.prefix(30))
    chain.scan(scan)
    try append(file, usageLine.dropFirst(30))
    chain.scan(scan)
    #expect(chain.burn == 20)
    #expect(chain.sessionTokens == 20)
}

/// A generic usage line (7 + 3 tokens) stamped at `stamp`.
private func datedUsageLine(_ stamp: String) -> Data {
    Data((#"{"type":"assistant","timestamp":""# + stamp + #"","model":"m","usage":{"input_tokens":7,"output_tokens":3}}"# + "\n").utf8)
}

/// A usage line stamped an hour ago by the real clock, for checks that read
/// usage back from a store: the store deletes agent_usage rows older than 30
/// days by the real clock on every write, so a fixed stamp would expire.
private func recentUsageLine() -> Data {
    datedUsageLine(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))
}

@Test func agentScanRereadsRotatedFile() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("f.jsonl")
    try usageLine.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    // Replaced by a larger file of genuinely new events: the old offset fits
    // inside it, only the identity shows it's new.
    let later = datedUsageLine("2026-11-24T11:00:00Z") + datedUsageLine("2026-11-24T11:05:00Z")
    try FileManager.default.removeItem(at: file)
    try later.write(to: file)
    chain.scan(scan)
    #expect(chain.burn == 30)
    #expect(chain.sessionTokens == 30)
    // Replaced atomically by a same-size file: still re-read, and its one
    // event newer than the session counts.
    try (datedUsageLine("2026-11-24T11:05:00Z") + datedUsageLine("2026-11-24T12:00:00Z")).write(to: file, options: .atomic)
    chain.scan(scan)
    #expect(chain.burn == 40)
    #expect(chain.sessionTokens == 40)
    #expect(chain.offsets[file.path] == Int64(later.count))
}

/// A copied or restored transcript (new inode, same bytes) must not count
/// its lines a second time — not in the session, not in hourly usage.
@Test func agentScanReplacedByIdenticalCopyCountsNothing() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("x.jsonl")
    let content = usageLine + datedUsageLine("2026-11-24T10:30:00Z")
    try content.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    let first = chain.scan(scan)
    try content.write(to: file, options: .atomic)
    let second = chain.scan(scan)
    #expect(first.identities[file.path] != second.identities[file.path])
    #expect(tokens(second.usage) == 0)
    #expect(chain.burn == 20)
    #expect(chain.sessionTokens == 20)
    #expect(chain.offsets[file.path] == Int64(content.count))
    // Nothing new, so the restart isn't growth.
    #expect(second.snapshot.sessions.first?.health == .ended)
}

/// Replaced by the old content plus one later line: only that line counts.
/// Undated lines in the recovery pass can't be placed and are skipped.
@Test func agentScanReplacedFileCountsOnlyNewerLines() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("x.jsonl")
    try usageLine.write(to: file)
    let scan = AgentScanner(providers: [GenericProvider()], roots: [(.other, root.path)])
    let first = scan.scan(now: now, processes: [])
    let undated = Data((#"{"type":"assistant","model":"m","usage":{"input_tokens":50,"output_tokens":50}}"# + "\n").utf8)
    try (usageLine + undated + datedUsageLine("2026-11-24T10:00:01Z")).write(to: file, options: .atomic)
    let second = scan.scan(now: now, previousSessions: first.sessions, offsets: first.offsets, identities: first.identities, processes: [])
    #expect(tokens(first.usage) + tokens(second.usage) == 20)
    #expect(second.sessions.first?.tokens.total == 20)
    #expect(second.sessions.first?.lastEventAt == ISO8601DateFormatter().date(from: "2026-11-24T10:00:01Z"))
}

/// A cutoff persisted by older builds uses the legacy parser's exact Date.
/// Replaying its last event after an upgrade must not count that event again.
@Test func agentScanResumeMatchesLegacyFractionalCutoff() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("legacy-cutoff.jsonl")
    let previous = "2026-11-24T10:00:00.123456Z"
    let next = "2026-11-24T10:00:00.124Z"
    try datedUsageLine(previous).write(to: file)
    let first = scanner(root).scan(now: now, processes: [])
    var saved = try #require(first.sessions.first)
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let legacyDate: Date = try #require(formatter.date(from: previous))
    saved.startedAt = legacyDate
    saved.lastEventAt = legacyDate
    let history = root.appendingPathComponent("history")
    do {
        let store = try HistoryStore(directory: history, now: now)
        try store.commitAgentScan(sessions: [saved], offsets: first.offsets, identities: first.identities, usage: first.usage)
    }

    let replacement = datedUsageLine(previous) + datedUsageLine(next)
    try replacement.write(to: file, options: .atomic)
    let store = try HistoryStore(directory: history, now: now)
    let sessions = try store.loadAgentSessions()
    let offsets = try store.loadScanOffsets()
    let identities = try store.loadScanIdentities()
    let usage = try store.loadAgentUsage(since: now.addingTimeInterval(-86400))
    #expect(sessions.first?.lastEventAt == saved.lastEventAt)
    #expect(tokens(usage) == 10)

    let resumed = scanner(root).scan(now: now, previousSessions: sessions, offsets: offsets, identities: identities,
                                    burn: usage, processes: [])
    #expect(identities[file.path] != resumed.identities[file.path])
    #expect(resumed.offsets[file.path] == Int64(replacement.count))
    #expect(tokens(resumed.usage) == 10)
    #expect(resumed.sessions.first?.tokens.total == 20)
    #expect(resumed.sessions.first?.lastEventAt == formatter.date(from: next))
    try store.commitAgentScan(sessions: resumed.sessions, offsets: resumed.offsets, identities: resumed.identities, usage: resumed.usage)
    #expect(try tokens(store.loadAgentUsage(since: now.addingTimeInterval(-86400))) == 20)
}

/// Same recovery for a model-tracking provider: cost and per-model pricing
/// see only the newer line, and the restart doesn't double the cost.
@Test func claudeTranscriptRestoredFromCopyKeepsCostOnce() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("projects/-Users-me-app")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let file = project.appendingPathComponent("s.jsonl")
    func line(_ stamp: String) -> Data {
        Data((#"{"timestamp":""# + stamp + #"","message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":1000000,"output_tokens":0},"content":[{"type":"tool_use","name":"Read"}]}}"# + "\n").utf8)
    }
    try line("2026-11-24T10:00:00Z").write(to: file)
    let scan = AgentScanner(providers: [ClaudeCodeProvider(root: root.path), GenericProvider()], roots: [(.claude, root.path)])
    let first = scan.scan(now: now, processes: [])
    #expect(first.sessions.first?.costUSD == 3)
    try line("2026-11-24T10:00:00Z").write(to: file, options: .atomic)
    let copied = scan.scan(now: now, previousSessions: first.sessions, offsets: first.offsets, identities: first.identities, processes: [])
    #expect(copied.sessions.first?.costUSD == 3)
    #expect(copied.sessions.first?.tools["Read"] == 1)
    #expect(copied.usage.isEmpty)
    try (line("2026-11-24T10:00:00Z") + line("2026-11-24T10:01:00Z")).write(to: file, options: .atomic)
    let grown = scan.scan(now: now, previousSessions: copied.sessions, offsets: copied.offsets, identities: copied.identities, processes: [])
    #expect(grown.sessions.first?.costUSD == 6)
    #expect(grown.sessions.first?.tokens.total == 2_000_000)
    #expect(grown.sessions.first?.tools["Read"] == 2)
    #expect(grown.usage.reduce(0) { $0 + ($1.cost[.claude] ?? 0) } == 3)
}

/// Device numbers can change across boots or remounts; the same inode at
/// the same path is the same file.
@Test func agentFileIdentityIgnoresDeviceRenumbering() {
    #expect(AgentFileID(device: 16777234, inode: 42).sameFile(as: AgentFileID(device: 16777235, inode: 42)))
    #expect(!AgentFileID(device: 1, inode: 42).sameFile(as: AgentFileID(device: 1, inode: 43)))
}

/// Two recent sessions in one project (e.g. after /clear) and one `claude`
/// process: the process backs one session only, and its footprint is
/// counted once.
@Test func sharedAgentProcessIsAssignedOnceAndCountedOnce() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("projects/-Users-me-app")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let formatter = ISO8601DateFormatter()
    func line(_ ago: TimeInterval) -> Data {
        Data((#"{"timestamp":""# + formatter.string(from: now.addingTimeInterval(-ago)) + #"","message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":5,"output_tokens":5}}}"# + "\n").utf8)
    }
    try line(120).write(to: project.appendingPathComponent("old.jsonl"))
    try line(30).write(to: project.appendingPathComponent("new.jsonl"))
    let scanner = AgentScanner(providers: [ClaudeCodeProvider(root: root.path), GenericProvider()], roots: [(.claude, root.path)])
    let result = scanner.scan(now: now, processes: [AgentProcess(pid: 4242, args: "/usr/local/bin/claude")])
    let byName = Dictionary(uniqueKeysWithValues: result.snapshot.sessions.map { (URL(fileURLWithPath: $0.filePath).lastPathComponent, $0) })
    #expect(byName["new.jsonl"]?.pid == 4242)
    #expect(byName["old.jsonl"]?.pid == nil)
    #expect(result.snapshot.processCounts[.claude] == 1)
    let measured = result.snapshot.withFootprints([ProcessMemory(pid: 4242, parent: 1, path: "", footprint: 1_000_000_000)])
    let summary = measured.runningSummary
    #expect(summary.processes == 1)
    #expect(summary.footprint == 1_000_000_000)
    #expect(summary.measured == 1)
}

/// The card's totals stay per process even if sessions do share a pid
/// (fixtures, older state), and pid-less live sessions count only up to the
/// processes no session holds.
@Test func runningSummaryCountsDistinctProcesses() {
    func session(_ name: String, pid: Int32?, footprint: UInt64?) -> AgentSession {
        var s = AgentSession(kind: .claude, sessionId: name, projectDir: "/p", filePath: "/\(name).jsonl")
        s.pid = pid; s.footprint = footprint; s.health = .live
        return s
    }
    var snapshot = AgentSnapshot()
    snapshot.sessions = [session("a", pid: 7, footprint: 500), session("b", pid: 7, footprint: 500), session("c", pid: nil, footprint: nil)]
    snapshot.processCounts = [.claude: 1]
    #expect(snapshot.runningSummary.processes == 1)
    #expect(snapshot.runningSummary.footprint == 500)
    snapshot.processCounts = [.claude: 2]
    #expect(snapshot.runningSummary.processes == 2)
    #expect(snapshot.runningSummary.measured == 1)
}

/// Agent commits honor history's low-disk guard: nothing is written and the
/// caller keeps its previous state, so the bytes count once space returns.
@Test func agentCommitSkipsWritesOnLowDisk() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    let file = root.appendingPathComponent("d.jsonl")
    try recentUsageLine().write(to: file)
    let store = try HistoryStore(directory: history, now: now)
    let scan = scanner(root)
    let now = Date()
    let first = scan.scan(now: now, processes: [])
    let low = DiskSpace(total: 500_000_000_000, free: 100_000_000, purgeable: 0, valid: true)
    #expect(throws: (any Error).self) {
        try store.commitAgentScan(sessions: first.sessions, offsets: first.offsets,
                                  identities: first.identities, usage: first.usage, disk: low)
    }
    #expect(try store.loadAgentSessions().isEmpty)
    #expect(try store.loadScanOffsets().isEmpty)
    #expect(try store.loadAgentUsage(since: .distantPast).isEmpty)
    let retry = scan.scan(now: now, processes: [])
    let roomy = DiskSpace(total: 500_000_000_000, free: 10_000_000_000, purgeable: 0, valid: true)
    try store.commitAgentScan(sessions: retry.sessions, offsets: retry.offsets,
                              identities: retry.identities, usage: retry.usage, disk: roomy)
    #expect(tokens(try store.loadAgentUsage(since: .distantPast)) == 10)
}

/// A transcript larger than one scan's read is taken in steps from the front:
/// nothing is skipped, nothing counts twice, and a partial last line waits.
@Test func agentScanReadsALargeBacklogInStepsWithoutSkipping() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("h.jsonl")
    let count = AgentScanner.maxFileRead * 2 / wideLine.count + 5
    var big = Data()
    for _ in 0..<count { big.append(wideLine) }
    big.append(wideLine.prefix(48))
    try big.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    #expect(chain.scan(scan).snapshot.catchingUp)
    let first = try #require(chain.offsets[file.path])
    #expect(first > 0 && first <= Int64(AgentScanner.maxFileRead), "one step from the front")
    #expect(chain.burn == first / Int64(wideLine.count) * 10)
    #expect(chain.scan(scan).snapshot.catchingUp)
    #expect(!chain.scan(scan).snapshot.catchingUp)
    #expect(chain.burn == Int64(count) * 10)
    #expect(chain.sessionTokens == Int64(count) * 10)
    #expect(chain.offsets[file.path] == Int64(big.count - 48))
    try append(file, wideLine.dropFirst(48))
    chain.scan(scan)
    #expect(chain.burn == Int64(count + 1) * 10)
}

/// Codex's counter is cumulative, so skipped bytes used to land in whichever
/// hour was read first. Read forward, each hour gets its own usage.
private func codexLine(_ total: Int64, _ stamp: String, padding: Int = 0) -> Data {
    Data((#"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","pad":"\#(String(repeating: "x", count: padding))","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0,"total_tokens":\#(total)}}}}"# + "\n").utf8)
}
private func codexScanner(_ root: URL) -> AgentScanner {
    AgentScanner(providers: [CodexProvider(root: root.path), GenericProvider()], roots: [(.codex, root.path)])
}
private func codexFile(_ root: URL) throws -> URL {
    let folder = root.appendingPathComponent("sessions/2026/11/24")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appendingPathComponent("rollout-2026-11-24T08-00-00-01234567-89ab-cdef-0123-456789abcdef.jsonl")
}

@Test func codexBacklogKeepsEachHoursTokens() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = try codexFile(root)
    var data = Data(), total: Int64 = 0
    // 30 lines of 100 KB an hour: 6 MB over two hours.
    for hour in ["08", "09"] {
        for minute in 10..<40 { total += 100; data.append(codexLine(total, "2026-11-24T\(hour):\(minute):00Z", padding: 100_000)) }
    }
    try data.write(to: file)
    let scan = codexScanner(root)
    var chain = Chain(), hours: [Date: Int64] = [:]
    for _ in 0..<5 {
        for bucket in chain.scan(scan).usage { hours[bucket.hour, default: 0] += bucket.tokens[.codex] ?? 0 }
    }
    #expect(hours.sorted { $0.key < $1.key }.map(\.value) == [3000, 3000])
    #expect(chain.sessionTokens == 6000)
}

/// Starting partway through a Codex transcript, the first total covers usage
/// from before: it sets the starting point and adds nothing, however many
/// scans pass before it shows up, and across a relaunch.
@Test func codexFirstCounterAfterAGapIsOnlyABaseline() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = try codexFile(root)
    try codexLine(1_000_000, "2026-11-20T09:00:00Z").write(to: file)
    var chain = Chain()
    chain.scan(codexScanner(root))
    #expect(chain.burn == 1_000_000, "read from the top, it all counts")
    // Retention or the saved-session limit dropped the session; the offset stays.
    chain.sessions = []; chain.burn = 0
    try append(file, Data((#"{"timestamp":"2026-11-24T09:00:00Z","type":"event_msg","payload":{"type":"agent_message"}}"# + "\n").utf8))
    chain.scan(codexScanner(root))
    #expect(chain.identities[file.path]?.awaitsBaseline == true)
    // Saved and loaded the way the store does it.
    chain.identities = try JSONDecoder().decode([String: AgentFileID].self, from: JSONEncoder().encode(chain.identities))
    try append(file, codexLine(1_500_000, "2026-11-24T10:00:00Z"))
    chain.scan(codexScanner(root))
    #expect(chain.burn == 0)
    #expect(chain.sessionTokens == 1_500_000)
    #expect(chain.sessions.first?.unpricedTokens == 1_500_000)
    try append(file, codexLine(1_500_040, "2026-11-24T10:05:00Z"))
    chain.scan(codexScanner(root))
    #expect(chain.burn == 40)
    #expect(chain.identities[file.path]?.awaitsBaseline == nil)
}

@Test func agentScanPassesOverALineLongerThanOneStep() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("long.jsonl")
    let long = Data((#"{"type":"user","text":""# + String(repeating: "x", count: AgentScanner.maxFileRead * 2 + 1000) + "\"}\n").utf8)
    try (wideLine + long + wideLine).write(to: file)
    var chain = Chain()
    let scan = scanner(root)
    for _ in 0..<5 { chain.scan(scan) }
    #expect(chain.burn == 20)
    #expect(chain.offsets[file.path] == Int64(wideLine.count * 2 + long.count))
}

/// A restored copy of a big transcript takes several scans to re-read; the
/// old lines stay uncounted in every one of them, not just the first.
@Test func replacedLargeTranscriptIsNotCountedAgainInLaterSteps() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("r.jsonl")
    let count = AgentScanner.maxFileRead * 2 / wideLine.count + 5
    var big = Data()
    for _ in 0..<count { big.append(wideLine) }
    try big.write(to: file)
    var chain = Chain()
    for _ in 0..<4 { chain.scan(scanner(root)) }
    #expect(chain.burn == Int64(count) * 10)
    let newer = Data(String(decoding: wideLine, as: UTF8.self).replacingOccurrences(of: "T10:00", with: "T11:00").utf8)
    let copy = root.appendingPathComponent("copy.tmp")
    try (big + newer).write(to: copy)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: copy, to: file)
    for _ in 0..<5 { chain.scan(scanner(root)) }
    #expect(chain.burn == Int64(count + 1) * 10)
    #expect(chain.identities[file.path]?.countAfter == nil)
}

/// Many large files at once don't make one scan read them all.
@Test func agentScanBoundsWhatOneScanReads() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let lines = AgentScanner.maxFileRead / wideLine.count
    var data = Data()
    for _ in 0..<lines { data.append(wideLine) }
    let files = AgentScanner.maxScanRead / AgentScanner.maxFileRead + 4
    for i in 0..<files { try data.write(to: root.appendingPathComponent("f\(i).jsonl")) }
    let scan = scanner(root)
    var chain = Chain()
    #expect(chain.scan(scan).snapshot.catchingUp)
    #expect(chain.offsets.values.reduce(0, +) <= Int64(AgentScanner.maxScanRead + AgentScanner.maxFileRead))
    #expect(!chain.scan(scan).snapshot.catchingUp)
    #expect(chain.burn == Int64(files * lines) * 10)
}

/// Working through old bytes isn't the transcript growing.
@Test func readingABacklogDoesNotLookLikeAZombie() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("z.jsonl")
    var big = Data()
    for _ in 0..<(AgentScanner.maxFileRead * 2 / wideLine.count + 5) { big.append(wideLine) }
    try big.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    for step in 0..<4 { #expect(chain.scan(scan).sessions.first?.health == .ended, "scan \(step)") }
    try append(file, wideLine)
    #expect(chain.scan(scan).sessions.first?.health == .zombie)
}

@Test func agentScanCountsConcurrentAppendsExactly() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("race.jsonl")
    FileManager.default.createFile(atPath: file.path, contents: nil)
    // Short enough that the whole run stays under one 2 MB step.
    let line = Data((#"{"type":"a","ts":1795514400,"usage":{"input":7,"output":3}}"# + "\n").utf8)
    let lines = 20_000
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    let done = DispatchSemaphore(value: 0)
    let path = file.path
    Thread.detachNewThread {
        let fd = open(path, O_WRONLY | O_APPEND)
        line.withUnsafeBytes { bytes in for _ in 0..<lines { _ = write(fd, bytes.baseAddress, line.count) } }
        close(fd)
        done.signal()
    }
    var finished = false
    while !finished {
        finished = done.wait(timeout: .now()) == .success
        chain.scan(scan)
    }
    #expect(chain.burn == Int64(lines) * 10)
    #expect(chain.sessionTokens == Int64(lines) * 10)
}

@Test func agentCommitRollsBackAndRetryCountsOnce() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    let file = root.appendingPathComponent("s.jsonl")
    let usageLine = recentUsageLine()
    try usageLine.write(to: file)
    let store = try HistoryStore(directory: history, now: now)
    let scan = scanner(root)
    let now = Date()
    let first = scan.scan(now: now, processes: [])
    try store.commitAgentScan(sessions: first.sessions, offsets: first.offsets, identities: first.identities, usage: first.usage)

    try append(file, usageLine)
    let second = scan.scan(now: now, previousSessions: first.sessions, offsets: first.offsets,
                           identities: first.identities, processes: [])
    #expect(tokens(second.usage) == 10)
    // The usage write is the last step, so sessions and offsets were already
    // written inside the transaction when it fails.
    try store.executeForTesting("CREATE TRIGGER fail_insert BEFORE INSERT ON agent_usage BEGIN SELECT RAISE(ABORT, 'injected'); END")
    try store.executeForTesting("CREATE TRIGGER fail_update BEFORE UPDATE ON agent_usage BEGIN SELECT RAISE(ABORT, 'injected'); END")
    #expect(throws: (any Error).self) {
        try store.commitAgentScan(sessions: second.sessions, offsets: second.offsets,
                                  identities: second.identities, usage: second.usage)
    }
    #expect(try store.loadScanOffsets() == first.offsets)
    #expect(try store.loadScanIdentities() == first.identities)
    #expect(try store.loadAgentSessions().map(\.tokens.total) == [10])
    #expect(tokens(try store.loadAgentUsage(since: .distantPast)) == 10)

    // The caller kept its previous state; the retry re-reads the same bytes.
    try store.executeForTesting("DROP TRIGGER fail_insert")
    try store.executeForTesting("DROP TRIGGER fail_update")
    let retry = scan.scan(now: now, previousSessions: try store.loadAgentSessions(), offsets: try store.loadScanOffsets(),
                          identities: try store.loadScanIdentities(), processes: [])
    try store.commitAgentScan(sessions: retry.sessions, offsets: retry.offsets, identities: retry.identities, usage: retry.usage)
    #expect(tokens(try store.loadAgentUsage(since: .distantPast)) == 20)
    #expect(try store.loadAgentSessions().map(\.tokens.total) == [20])
    #expect(try store.loadScanOffsets()[file.path] == Int64(usageLine.count * 2))
}

@Test func agentSessionsSharingAnIdBothPersist() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    for dir in ["a", "b"] {
        let sub = root.appendingPathComponent(dir)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try usageLine.write(to: sub.appendingPathComponent("same.jsonl"))
    }
    let result = scanner(root).scan(now: now, processes: [])
    #expect(Set(result.sessions.map(\.id)) == ["other:same"])
    #expect(result.sessions.count == 2)
    let store = try HistoryStore(directory: history, now: now)
    try store.commitAgentScan(sessions: result.sessions, offsets: result.offsets, identities: result.identities, usage: result.usage)
    let loaded = try HistoryStore(directory: history, now: now).loadAgentSessions()
    #expect(Set(loaded.map(\.filePath)) == Set(result.sessions.map(\.filePath)))
}

@Test func agentSessionsTableMigratesFromIdKey() throws {
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    // The rows below are dated 50–400 s after 1970; retention is measured from here.
    let fixtureEra = Date(timeIntervalSince1970: 1000)
    func row(_ id: String, _ path: String, _ last: String, input: Int) -> String {
        "('\(id)', 'other', '\(id)', '/p', NULL, \(last), \(last), '\(path)', 10, '[\"m\"]', '{\"input\":\(input),\"output\":0,\"cacheRead\":0,\"cacheWrite\":0}', '{}', NULL, 0, 'ended')"
    }
    do {
        // Rebuild the schema-1 table exactly as older builds created it.
        let store = try HistoryStore(directory: history, now: fixtureEra)
        try store.executeForTesting("DROP TABLE agent_sessions")
        try store.executeForTesting("CREATE TABLE agent_sessions (id TEXT PRIMARY KEY, kind TEXT, session_id TEXT, project_dir TEXT, pid INTEGER, started_at REAL, last_event_at REAL, file_path TEXT, file_offset INTEGER, models_json TEXT, tokens_json TEXT, tools_json TEXT, cost_usd REAL, unpriced_tokens INTEGER, health TEXT)")
        try store.executeForTesting("INSERT INTO agent_sessions VALUES \(row("a1", "/x/a.jsonl", "100", input: 1)), \(row("a2", "/x/a.jsonl", "200", input: 2)), \(row("b1", "/x/b.jsonl", "NULL", input: 3)), \(row("b2", "/x/b.jsonl", "50", input: 4)), \(row("c", "/x/c.jsonl", "300", input: 5))")
        try store.executeForTesting("PRAGMA user_version=1")
    }
    let store = try HistoryStore(directory: history, now: fixtureEra)
    #expect(try store.executeForTesting("PRAGMA user_version") == [["2"]])
    #expect(try store.executeForTesting("SELECT name FROM pragma_table_info('agent_sessions') WHERE pk > 0") == [["file_path"]])
    let loaded = Dictionary(uniqueKeysWithValues: try store.loadAgentSessions().map { ($0.filePath, $0) })
    #expect(loaded.count == 3)
    #expect(loaded["/x/a.jsonl"]?.tokens.input == 2) // most recent row wins
    #expect(loaded["/x/b.jsonl"]?.tokens.input == 4) // dated beats undated
    #expect(loaded["/x/c.jsonl"]?.models == ["m"])
    // Older builds insert positionally and may repeat an id; both still fit.
    try store.executeForTesting("INSERT INTO agent_sessions VALUES \(row("a2", "/y/a.jsonl", "400", input: 6))")
    // Reopening (as after an older build reset user_version) is a no-op.
    try store.executeForTesting("PRAGMA user_version=1")
    let reopened = try HistoryStore(directory: history, now: fixtureEra)
    #expect(try reopened.loadAgentSessions().count == 4)
    #expect(try reopened.executeForTesting("PRAGMA user_version") == [["2"]])
}

@Test func agentScanIdentitiesSurviveOldStyleSave() throws {
    let history = try tempDirectory(); defer { try? FileManager.default.removeItem(at: history) }
    let store = try HistoryStore(directory: history, now: now)
    // A database that only ever stored offsets loads with no identities.
    try store.saveScanOffsets(["/f.jsonl": 5])
    #expect(try store.loadScanIdentities().isEmpty)
    try store.saveScanOffsets(["/f.jsonl": 6], identities: ["/f.jsonl": AgentFileID(device: 1, inode: 2)])
    #expect(try store.loadScanOffsets() == ["/f.jsonl": 6])
    #expect(try store.loadScanIdentities() == ["/f.jsonl": AgentFileID(device: 1, inode: 2)])
}

@Test func agentScanDoesNotTreatAStuckPartialLineAsGrowth() throws {
    let root = try tempDirectory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("z.jsonl")
    try usageLine.write(to: file)
    let scan = scanner(root)
    var chain = Chain()
    chain.scan(scan)
    try append(file, usageLine.prefix(20))
    chain.scan(scan)
    let result = chain.scan(scan)
    #expect(result.snapshot.sessions.first?.health == .ended)
    try append(file, usageLine.dropFirst(20))
    #expect(chain.scan(scan).snapshot.sessions.first?.health == .zombie)
    #expect(chain.burn == 20)
}
