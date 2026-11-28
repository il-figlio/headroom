import Foundation
import Testing
@testable import HeadroomCore

private func reading(_ account: String?, windows: [QuotaWindow] = [], error: String? = nil,
                     fetchedAt: Date = Date(timeIntervalSince1970: 1_000)) -> QuotaReading {
    var r = QuotaReading(provider: account == nil ? .codex : .claude)
    r.account = account
    r.windows = windows
    r.error = error
    r.fetchedAt = fetchedAt
    if !windows.isEmpty { r.plan = "Max" }
    return r
}

private let w = [QuotaWindow(label: "5h", usedFraction: 0.4)]

@Test func quotaMergeKeepsPreviousOnErrorOnlyAndDropsGoneSources() {
    let previous = [reading("a", windows: w), reading("b", windows: w), reading("gone", windows: w)]
    let freshB = [QuotaWindow(label: "5h", usedFraction: 0.9)]
    let fresh = [reading("b", windows: freshB, fetchedAt: Date(timeIntervalSince1970: 2_000)),
                 reading("a", error: "boom", fetchedAt: Date(timeIntervalSince1970: 2_000)),
                 reading("new", error: "nope")]
    let merged = QuotaMerge.merge(previous: previous, fresh: fresh)
    #expect(merged.map(\.id) == ["claude/b", "claude/a", "claude/new"])
    #expect(merged[0].windows == freshB && merged[0].error == nil)
    #expect(merged[1].windows == w && merged[1].plan == "Max" && merged[1].error == "boom")
    #expect(merged[1].fetchedAt == Date(timeIntervalSince1970: 1_000))
    #expect(merged[2].windows.isEmpty && merged[2].error == "nope")
}

@Test func quotaCacheSaveNeverDowngrades() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quota-cache-\(UUID().uuidString)/quota-cache.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(QuotaCache.load(url).isEmpty)

    QuotaCache.save([reading("a", windows: w), reading(nil, windows: w)], to: url)
    #expect(QuotaCache.load(url).map(\.id) == ["claude/a", "codex"])

    QuotaCache.save([reading("a", error: "offline"), reading(nil, error: "offline")], to: url)
    let kept = QuotaCache.load(url)
    #expect(kept.allSatisfy { $0.windows == w && $0.error == "offline" && $0.fetchedAt == Date(timeIntervalSince1970: 1_000) })

    let newer = [QuotaWindow(label: "5h", usedFraction: 0.1)]
    QuotaCache.save([reading("a", windows: newer)], to: url)
    let replaced = QuotaCache.load(url)
    #expect(replaced.map(\.id) == ["claude/a"] && replaced[0].windows == newer && replaced[0].error == nil)

    try Data("not json".utf8).write(to: url)
    #expect(QuotaCache.load(url).isEmpty)
}

/// Limits turned off: the file goes, and only a later save brings it back.
@Test func quotaCacheRemoveDeletesTheFile() {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quota-cache-\(UUID().uuidString)/quota-cache.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    QuotaCache.remove(url)  // nothing there yet: fine
    QuotaCache.save([reading("a", windows: w)], to: url)
    #expect(FileManager.default.fileExists(atPath: url.path))

    QuotaCache.remove(url)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(QuotaCache.load(url).isEmpty)
    #expect(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path), "only the file is removed")

    // Turned on again: an error-only poll has no old usage to merge with.
    QuotaCache.save([reading("a", error: "offline")], to: url)
    #expect(QuotaCache.load(url).map(\.windows) == [[]])
}

@Test func quotaStalenessResetAndMostConstrained() {
    let now = Date(timeIntervalSince1970: 100_000)
    #expect(!reading("a", windows: w, fetchedAt: now.addingTimeInterval(-60)).isStale(now: now))
    #expect(reading("a", windows: w, fetchedAt: now.addingTimeInterval(-QuotaPolicy.staleAfter - 1)).isStale(now: now))
    #expect(reading("a", windows: w, error: "x", fetchedAt: now).isStale(now: now))

    let reset = QuotaWindow(label: "5h", usedFraction: 0.95, resetsAt: now.addingTimeInterval(-1))
    let atNow = QuotaWindow(label: "x", usedFraction: 0.99, resetsAt: now)
    let week = QuotaWindow(label: "Week", usedFraction: 0.6, resetsAt: now.addingTimeInterval(3600))
    let fable = QuotaWindow(label: "Fable", usedFraction: 0.3)
    #expect(reset.hasReset(now: now) && atNow.hasReset(now: now))
    #expect(!week.hasReset(now: now) && !fable.hasReset(now: now))
    #expect(abs(week.leftFraction - 0.4) < 1e-9)
    #expect(reading("a", windows: [reset, atNow, fable, week]).mostConstrained(now: now) == week)
    #expect(reading("a", windows: [reset]).mostConstrained(now: now) == nil)
    #expect(reading("a").mostConstrained(now: now) == nil)
}

private struct StubSource: QuotaSource {
    let provider: AgentKind
    let credentialPaths: [String] = []
    func fetch(home: URL) async -> QuotaReading { QuotaReading(provider: provider) }
}

/// A poll that lands after a sign-in went away keeps only the readings whose
/// source still has one; named Ante accounts are told apart by account.
@Test func readingsOfSignInsThatWentAwayAreDropped() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("quota-keep-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let ante = home.appendingPathComponent(AnteClaudeQuotaSource.executablePath)
    try FileManager.default.createDirectory(at: ante.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "#!/bin/sh\nexit 1\n".write(to: ante, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ante.path)
    let accounts = home.appendingPathComponent(AnteClaudeQuotaSource.directory)
    try FileManager.default.createDirectory(at: accounts, withIntermediateDirectories: true)
    try "{}".write(to: accounts.appendingPathComponent("work.json"), atomically: true, encoding: .utf8)
    let work = AnteClaudeQuotaSource.sources(home: home)
    #expect(work.map(\.account) == ["work"])

    var claudeCode = QuotaReading(provider: .claude)
    claudeCode.windows = w
    let fetched = [reading(nil, windows: w), claudeCode, reading("work", windows: w), reading("personal", windows: w)]
    #expect(fetched.map(\.id) == ["codex", "claude", "claude/work", "claude/personal"])

    // Claude Code's sign-in went (Keychain use turned off); Codex and one Ante account remain.
    let remaining: [any QuotaSource] = [StubSource(provider: .codex)] + work
    #expect(QuotaMerge.keep(fetched, stillOfferedBy: remaining).map(\.id) == ["codex", "claude/work"])
    // Claude Code's own sign-in is told apart from the Ante accounts.
    #expect(QuotaMerge.keep(fetched, stillOfferedBy: [StubSource(provider: .claude)]).map(\.id) == ["claude"])
    // Nothing left, nothing kept; everything left, order and content unchanged.
    #expect(QuotaMerge.keep(fetched, stillOfferedBy: []).isEmpty)
    let all: [any QuotaSource] = [StubSource(provider: .codex), StubSource(provider: .claude)] + work
    #expect(QuotaMerge.keep(Array(fetched.prefix(3)), stillOfferedBy: all).map(\.id) == ["codex", "claude", "claude/work"])
}

@Test func quotaCacheDropTakesOutOnlyTheNamedReadings() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("quota-drop-\(UUID().uuidString)/quota-cache.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    QuotaCache.drop(["claude"], at: url)  // nothing there yet: fine
    #expect(!FileManager.default.fileExists(atPath: url.path))

    var claudeCode = QuotaReading(provider: .claude)
    claudeCode.windows = w
    QuotaCache.save([reading(nil, windows: w), claudeCode, reading("work", windows: w)], to: url)
    #expect(QuotaSources.claudeCodeReadingID == claudeCode.id)

    QuotaCache.drop(["absent"], at: url)
    #expect(QuotaCache.load(url).map(\.id) == ["codex", "claude", "claude/work"])
    QuotaCache.drop([QuotaSources.claudeCodeReadingID], at: url)
    #expect(QuotaCache.load(url).map(\.id) == ["codex", "claude/work"], "the Ante account's reading is another id")
    // Saving an error-only reading afterwards can't bring the old values back.
    var failed = QuotaReading(provider: .claude)
    failed.error = "Claude sign-in expired"
    QuotaCache.save([reading(nil, windows: w), failed, reading("work", windows: w)], to: url)
    #expect(QuotaCache.load(url).first { $0.id == "claude" }?.windows.isEmpty == true)

    QuotaCache.drop(["codex", "claude", "claude/work"], at: url)
    #expect(!FileManager.default.fileExists(atPath: url.path), "an emptied cache is deleted")
}

/// Turning Keychain use off is counted, so a poll can tell it happened while it ran.
@Test func keychainForgetsAreCounted() {
    let before = QuotaSources.keychainForgetCount
    QuotaSources.forgetKeychainSignIn()
    #expect(QuotaSources.keychainForgetCount > before)
}
