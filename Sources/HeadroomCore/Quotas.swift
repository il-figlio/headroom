import Foundation

/// One subscription usage window as reported by a provider API
/// ("5-hour", "Weekly", "Monthly"). `usedFraction` is 0...1 of the window's
/// allowance; `resetsAt` is the window's reset instant when reported.
public struct QuotaWindow: Sendable, Codable, Equatable {
    public var label: String
    public var usedFraction: Double
    public var resetsAt: Date?
    /// Free-form extra text a source may attach (e.g. "unlimited", "38% left").
    public var detail: String?
    public init(label: String, usedFraction: Double, resetsAt: Date? = nil, detail: String? = nil) {
        self.label = label
        self.usedFraction = max(0, min(1, usedFraction))
        self.resetsAt = resetsAt
        self.detail = detail
    }
}

/// A provider's subscription/quota state, fetched by reusing local
/// credentials (OAuth tokens the vendor's own app already minted). Distinct
/// from `AgentSession`: transcripts measure local work, quota measures the
/// plan's remaining allowance — the two complement each other.
public struct QuotaReading: Identifiable, Sendable, Codable {
    public var id: String { account.map { "\(provider.rawValue)/\($0)" } ?? provider.rawValue }
    /// Provider family; reuses AgentKind so colors/labels stay consistent.
    public var provider: AgentKind
    /// Plan name when the source exposes one ("Pro", "Max", "Plus").
    public var plan: String?
    /// Usage windows, most-urgent first (session before weekly).
    public var windows: [QuotaWindow] = []
    /// Credit/balance line when the provider exposes one (Codex credits).
    public var balance: String?
    /// Local account label when a provider has multiple named sign-ins.
    public var account: String?
    public var fetchedAt = Date()
    /// Non-nil when the fetch failed; stale readings keep their last values
    /// so a transient error doesn't blank the card.
    public var error: String?
    public init(provider: AgentKind) { self.provider = provider }
}

/// Poll cadence shared by the monitor and the Limits card's staleness label.
public enum QuotaPolicy {
    public static let interval: TimeInterval = 15 * 60
    /// A reading older than this is labeled with its last successful fetch time.
    public static let staleAfter: TimeInterval = 2 * interval
    /// Opening the panel asks for fresh limits, but hovering over the notch
    /// opens it too: these polls are never closer together than this. The
    /// card's refresh button isn't held to it.
    public static let minimumOpenInterval: TimeInterval = 60
    /// The last-poll time to carry on with once the panel opens: "never", so
    /// the next sample polls, unless a poll started less than
    /// `minimumOpenInterval` ago. A clock that moved backwards counts as due.
    public static func lastPollAfterOpening(_ lastPollAt: Date, now: Date) -> Date {
        let elapsed = now.timeIntervalSince(lastPollAt)
        return elapsed >= 0 && elapsed < minimumOpenInterval ? lastPollAt : .distantPast
    }
    /// Whether to start a poll. With Limits off nothing quota-related runs:
    /// no credential checks (Settings doesn't look for sign-ins either), no
    /// CLI, no network, and nothing from earlier polls is kept (see
    /// `QuotaSources.forgetCredentials` and `QuotaCache.remove`). A clock
    /// that moved backwards counts as due.
    public static func shouldPoll(enabled: Bool, inFlight: Bool, lastPollAt: Date, now: Date) -> Bool {
        guard enabled, !inFlight else { return false }
        let elapsed = now.timeIntervalSince(lastPollAt)
        return elapsed < 0 || elapsed >= interval
    }
}

/// A quota source uses existing local sign-ins to obtain subscription
/// readings from a provider API or the CLI that owns the sign-in.
/// Failures are embedded in the returned reading.
public protocol QuotaSource: Sendable {
    var provider: AgentKind { get }
    /// Credential file(s) this source needs; used to skip sources with no
    /// sign-in before any network attempt is made.
    var credentialPaths: [String] { get }
    /// True when a sign-in exists. The default checks the credential files;
    /// Claude also checks Claude Code's Keychain item (attributes only).
    func hasCredentials(home: URL) -> Bool
    /// Fetch a fresh reading. Implementations must return a reading even on
    /// failure (provider set, `error` describing what went wrong).
    func fetch(home: URL) async -> QuotaReading
    /// Drops everything the source keeps in memory between polls: a cached
    /// token, the last good reading, a Retry-After gate. The default does
    /// nothing, for sources that keep nothing.
    func forget()
}

public extension QuotaSource {
    func hasCredentials(home: URL) -> Bool {
        credentialPaths.contains { FileManager.default.fileExists(atPath: home.appendingPathComponent($0).path) }
    }
    func forget() {}
}

/// All quota sources, in display order. A source only participates when its
/// sign-in exists (a credential file, or Claude Code's Keychain item while
/// Keychain use is on) — nothing is fetched for providers the user doesn't
/// use. `shared` returns the same instances every call so per-source
/// last-good and rate-limit state survive between polls.
public enum QuotaSources {
    public static let shared: [any QuotaSource] = [
        CodexQuotaSource(), ClaudeQuotaSource(),
    ]

    /// Sources to poll, and whether named Ante accounts are hiding Claude
    /// Code's own sign-in.
    public struct Selection {
        public var sources: [any QuotaSource]
        public var claudeCodeHidden: Bool
    }

    /// Named Ante accounts replace the Claude Code source (product decision);
    /// it isn't even probed then, so the Keychain is left alone.
    static func select(home: URL, from candidates: [any QuotaSource],
                       ante: [AnteClaudeQuotaSource]? = nil) -> Selection {
        let ante = ante ?? AnteClaudeQuotaSource.sources(home: home)
        let kept = candidates.filter { source in
            if !ante.isEmpty, source is ClaudeQuotaSource { return false }
            return source.hasCredentials(home: home)
        }
        return Selection(sources: kept + ante, claudeCodeHidden: !ante.isEmpty)
    }

    /// Providers with a usable sign-in on this machine.
    public static func credentialed(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [any QuotaSource] {
        select(home: home, from: shared).sources
    }

    /// What Settings lists under "Sign-ins on this Mac".
    public struct Detected: Equatable, Sendable {
        /// e.g. ["Codex", "Claude (Claude Code — Keychain)"] or ["Claude (Ante: personal, work)"].
        public var names: [String]
        /// Named Ante accounts are in use, so Claude Code's own sign-in isn't shown.
        public var claudeCodeHidden: Bool
        public init(names: [String], claudeCodeHidden: Bool) {
            self.names = names; self.claudeCodeHidden = claudeCodeHidden
        }
    }

    /// Built from file existence, file names and Keychain item existence;
    /// no file is opened and no secret is read. Settings calls this only
    /// while Limits is on.
    public static func detect(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Detected {
        detect(home: home, from: shared)
    }

    static func detect(home: URL, from candidates: [any QuotaSource], ante: [AnteClaudeQuotaSource]? = nil) -> Detected {
        let selection = select(home: home, from: candidates, ante: ante)
        var names: [String] = []
        for kind in [AgentKind.codex, .claude] {
            for source in selection.sources where source.provider == kind && !(source is AnteClaudeQuotaSource) {
                if let claude = source as? ClaudeQuotaSource {
                    let origins = claude.detectedOrigins(home: home)
                    let ways = origins.compactMap { origin -> String? in
                        switch origin {
                        case .claudeFile: return "file"
                        case .keychain: return "Keychain"
                        case .anteFile: return nil
                        }
                    }
                    if !ways.isEmpty { names.append("\(kind.title) (Claude Code — \(ways.joined(separator: ", ")))") }
                    if origins.contains(.anteFile) { names.append("\(kind.title) (Ante)") }
                } else {
                    names.append(kind.title)
                }
            }
            let accounts = selection.sources.compactMap { $0 as? AnteClaudeQuotaSource }.filter { $0.provider == kind }.map(\.account)
            if !accounts.isEmpty { names.append("\(kind.title) (Ante: \(accounts.joined(separator: ", ")))") }
        }
        return Detected(names: names, claudeCodeHidden: selection.claudeCodeHidden)
    }

    /// Display names only; see `detect`.
    public static func detectedNames(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        detect(home: home).names
    }

    /// Asks the Claude Code source whether its sign-in changed since a
    /// credential failure (metadata only; free when nothing failed).
    public static func claudeSignInChanged(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        shared.contains { ($0 as? ClaudeQuotaSource)?.noteSignInChange(home: home) == true }
    }

    /// Limits was turned off: drops what the shared sources and the Ante
    /// poller hold in memory (the cached Claude token, last good readings,
    /// Retry-After gates), so nothing from a sign-in outlives the switch.
    /// A poll still in flight can put some of it back; call this again
    /// once that poll has landed.
    public static func forgetCredentials() async {
        await forgetCredentials(in: shared, poller: .shared)
    }

    static func forgetCredentials(in sources: [any QuotaSource], poller: AntePoller) async {
        for source in sources { source.forget() }
        await poller.forget()
    }

    static let forgetting = PendingForget()

    /// `forgetCredentials` without waiting for it: the work runs in the
    /// background, after any forget started earlier. A poll calls
    /// `forgettingFinished` before it fetches, so turning Limits off and
    /// straight back on can't drop what the next fetch caches.
    public static func startForgettingCredentials() {
        forgetting.start { await forgetCredentials() }
    }

    /// Returns once every forget started so far has finished.
    public static func forgettingFinished() async {
        await forgetting.wait()
    }

    /// The user pressed Connect for Claude Code's Keychain sign-in; see
    /// `ClaudeQuotaSource.connectKeychain`. Runs off the main thread: macOS
    /// may hold the read while its sheet is up.
    public static func connectClaudeKeychain(home: URL = FileManager.default.homeDirectoryForCurrentUser)
        -> ClaudeQuotaSource.KeychainConnection {
        guard let claude = shared.lazy.compactMap({ $0 as? ClaudeQuotaSource }).first else {
            return .failed("Claude usage isn't available in this build.")
        }
        return claude.connectKeychain(home: home)
    }

    /// Claude Code was disconnected in Settings: the Claude Code
    /// source drops a Keychain token and the reading fetched with it now.
    /// File sign-ins and other sources are untouched. Returns true when the
    /// Claude Code reading being shown may have been fetched with the
    /// Keychain token, so the caller takes it off the card and out of the
    /// cache too (`claudeCodeReadingID`).
    @discardableResult
    public static func forgetKeychainSignIn() -> Bool {
        forgetKeychainSignIn(in: shared) { keychainForgets.increment() }
    }

    /// The count moves only after every source has forgotten. A poll reads
    /// it before fetching: if it reads the old value, its landing sees the
    /// change and drops the reading; if it reads the new one, the sources
    /// have nothing from the Keychain left to hand it. Counting first would
    /// leave a gap in which a fetch still gets the Keychain reading replayed
    /// and nothing filters it out.
    static func forgetKeychainSignIn(in sources: [any QuotaSource], thenCount count: () -> Void) -> Bool {
        var mayBeShown = false
        for case let claude as ClaudeQuotaSource in sources where claude.forgetKeychainSignIn() { mayBeShown = true }
        count()
        return mayBeShown
    }

    /// The id of the reading from Claude Code's own sign-in (named Ante
    /// accounts carry their account name).
    public static let claudeCodeReadingID = AgentKind.claude.rawValue

    private static let keychainForgets = Counter()
    /// How many times Keychain use has been turned off. A poll compares the
    /// value from before its fetch with the one at landing: if it moved, the
    /// Claude Code reading it carries may be a Keychain one and is dropped.
    public static var keychainForgetCount: Int { keychainForgets.value }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }

    /// Replaces the Claude Code reading's stale error while a retry runs.
    public static func markClaudeSignInChanged(_ readings: [QuotaReading]) -> [QuotaReading] {
        readings.map { reading in
            guard reading.provider == .claude, reading.account == nil, reading.error != nil else { return reading }
            var marked = reading
            marked.error = ClaudeQuotaSource.signInChangedMessage
            return marked
        }
    }
}

/// Background forgets, run one after another; `wait` returns once every
/// forget started before it was called has finished.
final class PendingForget: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    func start(_ work: @escaping @Sendable () async -> Void) {
        lock.lock(); defer { lock.unlock() }
        let previous = last
        last = Task.detached(priority: .utility) {
            await previous?.value
            await work()
        }
    }

    func wait() async {
        await current()?.value
    }

    private func current() -> Task<Void, Never>? {
        lock.lock(); defer { lock.unlock() }
        return last
    }
}

/// Fetches all credentialed sources concurrently, preserving the
/// `QuotaSources.shared` display order. Runs entirely off-main; each source
/// is responsible for its own timeout and error embedding.
public enum QuotaFetcher {
    public static func fetchAll(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> [QuotaReading] {
        await fetchAll(sources: QuotaSources.credentialed(home: home), home: home)
    }

    public static func fetchAll(sources: [any QuotaSource], home: URL) async -> [QuotaReading] {
        guard !sources.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, QuotaReading).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask { (index, await source.fetch(home: home)) }
            }
            var out = Array(repeating: QuotaReading?.none, count: sources.count)
            for await (index, reading) in group { out[index] = reading }
            return out.compactMap { $0 }
        }
    }
}

public extension QuotaWindow {
    /// Remaining share of the window's allowance, 0...1.
    var leftFraction: Double { 1 - usedFraction }
    /// True once the reported reset instant has passed; the stored
    /// `usedFraction` then describes an expired window.
    func hasReset(now: Date = Date()) -> Bool { resetsAt.map { $0 <= now } ?? false }
}

public extension QuotaReading {
    /// The last fetch failed, or the values are older than `QuotaPolicy.staleAfter`.
    func isStale(now: Date = Date()) -> Bool {
        error != nil || now.timeIntervalSince(fetchedAt) > QuotaPolicy.staleAfter
    }
    /// Highest-usage window that hasn't reset yet; nil when none qualifies.
    func mostConstrained(now: Date = Date()) -> QuotaWindow? {
        windows.filter { !$0.hasReset(now: now) }.max { $0.usedFraction < $1.usedFraction }
    }
    /// Keep provider order. If the plan no longer reports any pinned window,
    /// return to automatic selection without discarding the preference.
    func monitorWindows(pinned: [String], now: Date) -> [QuotaWindow] {
        let selected = windows.filter { pinned.contains($0.label) }
        if !selected.isEmpty { return selected }
        return mostConstrained(now: now).map { [$0] } ?? []
    }
    /// Something worth showing besides an error line.
    internal var hasUsage: Bool { !windows.isEmpty || balance != nil }
}

/// Combines a new poll with what is already displayed so a failed fetch
/// dims the last good values instead of blanking them.
public enum QuotaMerge {
    /// Order and membership follow `fresh` (sources that disappeared are
    /// dropped). A fresh reading that only carries an error keeps the
    /// previous reading's windows/plan/balance/fetchedAt and takes the new error.
    public static func merge(previous: [QuotaReading], fresh: [QuotaReading]) -> [QuotaReading] {
        let byID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return fresh.map { reading in
            guard let error = reading.error, !reading.hasUsage,
                  var kept = byID[reading.id], kept.hasUsage else { return reading }
            kept.error = error
            return kept
        }
    }
}

public extension QuotaMerge {
    /// The readings whose source still has a sign-in. A sign-in can go while
    /// a poll runs (Keychain use turned off, a file removed); its reading
    /// must not reach the card or the cache when the poll lands.
    static func keep(_ readings: [QuotaReading], stillOfferedBy sources: [any QuotaSource]) -> [QuotaReading] {
        let offered = Set(sources.map { source -> String in
            if let ante = source as? AnteClaudeQuotaSource { return "\(ante.provider.rawValue)/\(ante.account)" }
            return source.provider.rawValue
        })
        return readings.filter { offered.contains($0.id) }
    }
}

/// On-disk copy of the last readings (Monitor keeps it in Application Support)
/// for instant display after relaunch. It holds plan names, account names
/// and usage, never a token, and is deleted when Limits is turned off.
public enum QuotaCache {
    public static func load(_ url: URL) -> [QuotaReading] {
        guard let data = try? Data(contentsOf: url),
              let readings = try? JSONDecoder().decode([QuotaReading].self, from: data) else { return [] }
        return readings
    }

    /// Writes `readings` merged over what is already on disk, so an entry
    /// with usage is never replaced by an error-only one.
    public static func save(_ readings: [QuotaReading], to url: URL) {
        let merged = QuotaMerge.merge(previous: load(url), fresh: readings)
        guard let data = try? JSONEncoder().encode(merged) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Takes the readings with these ids out of the cache file, deleting it
    /// when none is left. A missing or unreadable file is fine.
    public static func drop(_ ids: Set<String>, at url: URL) {
        let cached = load(url)
        let kept = cached.filter { !ids.contains($0.id) }
        guard kept.count != cached.count else { return }
        guard !kept.isEmpty, let data = try? JSONEncoder().encode(kept) else { return remove(url) }
        try? data.write(to: url, options: .atomic)
    }

    /// Deletes the cache file (Limits was turned off). A directory at this path is kept.
    public static func remove(_ url: URL) {
        _ = unlink(url.path)
    }
}
