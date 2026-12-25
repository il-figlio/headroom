import AppKit
import Combine
import HeadroomCore
import os
import ServiceManagement

extension Pressure {
    var color: NSColor {
        switch self {
        case .normal: return Palette.good
        case .warning: return Palette.attention
        case .critical: return Palette.critical
        case .unknown: return .secondaryLabelColor
        }
    }
}

extension DiskUrgency {
    var color: NSColor {
        switch self {
        case .ample: return Palette.good
        case .low: return Palette.attention
        case .critical: return Palette.critical
        }
    }
}

/// All termination paths revalidate identity so a stale row cannot quit a reused PID.
enum AppTermination {
    static func resolve(_ identity: AppIdentity) -> NSRunningApplication? {
        guard identity.pid != ProcessInfo.processInfo.processIdentifier,
              identity.bundleIdentifier != "com.apple.finder",
              let app = NSRunningApplication(processIdentifier: identity.pid),
              !app.isTerminated, app.activationPolicy == .regular,
              app.bundleURL?.path == identity.bundlePath,
              app.bundleIdentifier == identity.bundleIdentifier,
              let launched = identity.launchDate, app.launchDate == launched else { return nil }
        return app
    }
    static func request(_ identity: AppIdentity, force: Bool) -> Bool {
        guard let app = resolve(identity) else { return false }
        return force ? app.forceTerminate() : app.terminate()
    }
}

/// Signposts (subsystem org.headroom.app, category "sampling") plus one
/// debug-level duration line per interval. Both are near-free unless a
/// signpost/debug consumer is attached (`log stream --signpost --level debug`).
enum SamplingTrace {
    static let signposter = OSSignposter(subsystem: "org.headroom.app", category: "sampling")
    static let logger = Logger(subsystem: "org.headroom.app", category: "sampling")
    struct Interval {
        let name: StaticString
        let state: OSSignpostIntervalState
        let start: UInt64
    }
    static func begin(_ name: StaticString) -> Interval {
        Interval(name: name, state: signposter.beginInterval(name, id: signposter.makeSignpostID()),
                 start: DispatchTime.now().uptimeNanoseconds)
    }
    static func end(_ interval: Interval) {
        signposter.endInterval(interval.name, interval.state)
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- interval.start) / 1_000_000
        logger.debug("\(interval.name.description, privacy: .public) \(ms, format: .fixed(precision: 1), privacy: .public) ms")
    }
}

final class MemoryMonitor: ObservableObject {
    let isPreview: Bool
    @Published private(set) var memory = SystemMemory.read()
    @Published private(set) var disk = DiskSpace.read()
    @Published private(set) var apps: [AppMemory] = []
    /// What `apps` leaves out; read with it.
    @Published private(set) var unattributed: UnattributedMemory?
    @Published private(set) var loading = true
    @Published private(set) var pending = Set<Int32>()
    @Published var message: String?
    @Published var placement: Placement {
        didSet { UserDefaults.standard.set(placement.rawValue, forKey: "placement"); placementChanged?() }
    }
    @Published private(set) var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var alertVisible = false
    @Published private(set) var trends = TrendSummary()
    @Published private(set) var consumers = ConsumerScan()
    /// Detected coding-agent sessions and today's token totals. "Today" is
    /// the scan's reading of hourly burn (`agentBurnBuckets` plus the scan's
    /// own usage), so it survives a relaunch with history on.
    @Published private(set) var agents = AgentSnapshot()
    /// Hourly token/cost burn per agent family over the trailing 48h,
    /// ascending by hour. Hours with no usage are omitted — the chart
    /// renders the sparse buckets as-is rather than zero-filling gaps.
    @Published private(set) var agentBurn: [HourBurn] = []
    /// Subscription quota windows per provider, fetched by reusing the local
    /// OAuth credentials the CLIs already minted (Codex ~/.codex/auth.json,
    /// Claude ~/.claude/.credentials.json). Read-only — tokens are never
    /// refreshed or written back; the owning CLI does that itself. Empty, and
    /// never fetched, while `AppPreferences.limitsEnabled` is off.
    @Published private(set) var quotas: [QuotaReading] = []
    @Published private(set) var refreshingLimits = false
    private(set) var pace = QuotaPace()
    /// Non-nil while a consumer scan runs; shows progress for the storage view.
    @Published private(set) var consumerScanText: String?
    @Published private(set) var historyError: String?
    /// Where a damaged history database was kept, until the user dismisses
    /// the notice; it survives a relaunch because the panel may not have been
    /// open when it happened.
    @Published private(set) var damagedHistory: String? {
        didSet { UserDefaults.standard.set(damagedHistory, forKey: "damagedHistory") }
    }
    var damagedHistoryNotice: String? {
        damagedHistory.map { "The history database was damaged, so Headroom started a new one. The old files are kept in \(($0 as NSString).abbreviatingWithTildeInPath)." }
    }
    func dismissDamagedHistory() { damagedHistory = nil }
    func revealDamagedHistory() { damagedHistory.map(reveal) }
    /// The move out of the legacy folder didn't finish at launch, so this
    /// launch never opens history (see `withHistory`); the next launch retries.
    let historyMoveBlocked: Bool
    /// `historyError` as Settings and the History window show it.
    var historyProblem: String? {
        guard let historyError else { return nil }
        return historyMoveBlocked ? historyError : "History couldn't be saved: \(historyError)"
    }
    /// Main-owned. The latest record() and agent load/commit outcomes behind
    /// `historyError`, tracked apart so a successful agent commit clears only
    /// its own error and a successful record() doesn't hide a failing commit.
    private var recordError: String?
    private var agentSaveError: String?
    @Published var historyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(historyEnabled, forKey: "historyEnabled")
            if historyEnabled { queue.async { [weak self] in self?.lastRecordedAt = .distantPast }; sample() }
        }
    }
    var menuTracking = false
    var placementChanged: (() -> Void)?
    var changed: (() -> Void)?
    var openActivityMonitor: (() -> Void)?
    enum Pane: String, CaseIterable { case monitor, trends, settings }
    @Published var pane: Pane = .monitor
    let settings = SettingsRouter()
    var checkForUpdates: (() -> Void)?
    let updater = UpdateChecker()
    /// Main-owned, like `historyEnabled`; each sample snapshots both.
    private(set) var detailed = false
    private let queue = DispatchQueue(label: "org.headroom.sampling", qos: .utility)
    private let scanQueue = DispatchQueue(label: "org.headroom.consumerscan", qos: .utility)
    private var scanner: ConsumerScanner?
    private var timer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure?
    /// Main-owned. A sample requested while one is in flight sets
    /// `samplePending`, and exactly one more runs when the current one lands.
    private var busy = false
    private var samplePending = false
    /// Main-owned. Pressure changes the kernel reported since the last sample
    /// started. The event says what the pressure was; by the time a sample
    /// reads it, a short spike can be over.
    private var pressureEvents: [(pressure: Pressure, at: Date)] = []
    private var sleeping = false
    /// Main-owned mirror of the Agents widget, to notice it being turned on.
    private var agentsVisible = false
    private var panelOpenTrace: SamplingTrace.Interval?
    private var order: [Int32] = []
    // Everything below is confined to `queue`.
    private let history = HistoryKeeper()
    private let agentScanner = AgentScanner()
    private var lastAgentScanAt = Date.distantPast
    private var agentSessions: [AgentSession] = []
    private var agentOffsets: [String: Int64] = [:]
    private var agentIdentities: [String: AgentFileID] = [:]
    /// Latest scan's snapshot, re-measured for footprints between scans.
    private var lastAgentSnapshot: AgentSnapshot?
    /// Burn accumulation mirrored into the published `agentBurn`; seeded from
    /// `agent_usage` when agent state first loads.
    private var agentBurnBuckets: [HourBurn] = []
    private var agentStateLoaded = false
    /// Quota polls follow `QuotaPolicy.interval` — Anthropic's usage endpoint
    /// rate-limits hard, and these windows move slowly anyway.
    private var lastQuotaFetchAt = Date.distantPast
    private var quotaFetchInFlight = false
    /// Queue-confined. The last poll found no sign-in and cleared the
    /// readings, the cache file and the sources' memory; set so that isn't
    /// repeated on every sample until a sign-in shows up again.
    private var quotasClearedForNoSignIn = false
    /// Claude Code sign-in change checks (metadata only) run at most this often.
    private var lastSignInCheckAt = Date.distantPast
    /// Instant display after relaunch; lives in our own Application Support dir.
    private static let quotaCacheURL = HistoryStore.defaultDirectory.appendingPathComponent("quota-cache.json")
    /// Burn window shown by the panel chart.
    private static let burnWindow: TimeInterval = 48 * 3600
    /// Authoritative record state, compared against the *fresh* pressure reading.
    private var lastRecordedAt = Date.distantPast
    private var recordedPressure: Pressure = .unknown
    /// The last pressure written to history, by a record or as a change of its own.
    private var notedPressure: Pressure = .unknown
    private var iconCache: [String: NSImage?] = [:]

    init(preview: Bool = false, machine: ScreenshotFixtures.Machine = .laptop, historyMoveBlocked: Bool = false) {
        isPreview = preview
        self.historyMoveBlocked = historyMoveBlocked && !preview
        if preview {
            placement = .automatic; historyEnabled = true
            let demo = ScreenshotFixtures(machine: machine)
            memory = demo.memory; disk = demo.disk; apps = demo.apps; unattributed = demo.unattributed
            trends = demo.summary; consumers = demo.summary.consumers; quotas = demo.quotas
            agents = demo.agents; agentBurn = demo.agentBurn // UI-STUB: preview-only demo agents for screenshots
            loading = false
            return
        }
        placement = Placement(rawValue: UserDefaults.standard.string(forKey: "placement") ?? "") ?? .automatic
        historyEnabled = UserDefaults.standard.object(forKey: "historyEnabled") as? Bool ?? true
        agentsVisible = PanelWidgets.shared.isVisible(.agents)
        damagedHistory = UserDefaults.standard.string(forKey: "damagedHistory")
        history.movedAside = { [weak self] folder in
            DispatchQueue.main.async { self?.damagedHistory = folder.path }
        }
        pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressureSource?.setEventHandler { [weak self] in
            guard let self else { return }
            // The source uses the kernel's own values: normal 1, warning 2, critical 4.
            if let event = self.pressureSource?.data {
                self.pressureEvents.append((Pressure.fromKernel(Int(event.rawValue)), Date()))
            }
            self.sample()
        }
        pressureSource?.resume()
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        notifications.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        notifications.addObserver(self, selector: #selector(appsChanged), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        notifications.addObserver(self, selector: #selector(appsChanged), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuStarted), name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuEnded), name: NSMenu.didEndTrackingNotification, object: nil)
        // Enqueued before the first timer sample: the quota cache is on screen
        // (and is the merge base) before any fetch can land; agent state loads
        // lazily on the first scan, and only if Agents is visible.
        let limitsEnabled = AppPreferences.shared.limitsEnabled
        queue.async { [weak self] in
            guard let self else { return }
            // Off: a cache left by an earlier launch (or an earlier build) goes too.
            if limitsEnabled { self.loadQuotaCache() } else { self.savedQuotaCaches.forEach(QuotaCache.remove) }
            do {
                let summary = try self.withHistory { try $0.summary() }
                DispatchQueue.main.async {
                    self.trends = summary
                    self.consumers = summary.consumers
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.historyError = message }
            }
            let now = Date()
            if QuotaPolicy.shouldPoll(enabled: limitsEnabled, inFlight: self.quotaFetchInFlight,
                                      lastPollAt: self.lastQuotaFetchAt, now: now) {
                self.pollQuotas(now: now)
            }
        }
        schedule()
    }

    static func identities() -> [AppIdentity] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }.map {
            AppIdentity(pid: $0.processIdentifier, name: $0.localizedName ?? "Application",
                        bundlePath: $0.bundleURL?.path ?? "", bundleIdentifier: $0.bundleIdentifier, launchDate: $0.launchDate)
        }
    }

    func setDetailed(_ value: Bool) {
        guard !isPreview else { return }
        guard detailed != value else { return }
        detailed = value
        if value {
            order = []; loading = apps.isEmpty
            panelOpenTrace = SamplingTrace.begin("panel.open")
            // Opening the panel wants fresh limits, not a 15-minute-old cache,
            // but hovering opens it too, so not on every opening.
            queue.async { [weak self] in
                guard let self else { return }
                self.lastQuotaFetchAt = QuotaPolicy.lastPollAfterOpening(self.lastQuotaFetchAt, now: Date())
            }
        } else {
            panelOpenTrace = nil
        }
        schedule()
    }
    func refresh() { order = []; sample() }
    func refreshLimits() {
        guard !isPreview, AppPreferences.shared.limitsEnabled, !refreshingLimits else { return }
        queue.async { [weak self] in self?.lastQuotaFetchAt = .distantPast }
        sample()
    }
    /// PanelWidgets changed. Turning Agents on scans on the very next sample;
    /// turning it off stops all agent work from the next sample on.
    func widgetsChanged() {
        guard !isPreview else { return }
        let visible = PanelWidgets.shared.isVisible(.agents)
        let turnedOn = visible && !agentsVisible
        agentsVisible = visible
        guard turnedOn else { return }
        queue.async { [weak self] in self?.lastAgentScanAt = .distantPast }
        sample()
    }
    /// Limits turned on: show the cache and poll on the next sample. Off:
    /// clear the card, forget the sign-ins held in memory and delete the
    /// cache file; an in-flight poll's result is discarded on landing.
    func limitsChanged() {
        guard !isPreview else { return }
        pace = QuotaPace()
        guard AppPreferences.shared.limitsEnabled else {
            quotas = []
            queue.async { [weak self] in self?.forgetQuotas() }
            return
        }
        queue.async { [weak self] in
            self?.lastQuotaFetchAt = .distantPast
            self?.loadQuotaCache()
        }
        sample()
    }
    private func schedule() {
        timer?.cancel(); timer = nil
        guard !sleeping else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: detailed ? 2 : 15, leeway: .milliseconds(detailed ? 250 : 1500))
        source.setEventHandler { [weak self] in self?.sample() }
        timer = source
        source.resume()
    }
    /// Main thread. Memory and disk publish as soon as they're read; app
    /// enumeration, history, agents and quotas follow on the same queue pass.
    private func sample() {
        guard !isPreview, !sleeping else { return }
        if busy { samplePending = true; return }
        busy = true
        let date = Date()
        let detailed = detailed, historyEnabled = historyEnabled
        let agentsVisible = PanelWidgets.shared.isVisible(.agents)
        let limitsEnabled = AppPreferences.shared.limitsEnabled
        let pressureEvents = historyEnabled ? pressureEvents : []
        self.pressureEvents = []
        let fullTrace = SamplingTrace.begin("sample")
        let freshTrace = SamplingTrace.begin("sample.fresh")
        queue.async { [weak self] in
            guard let self else { return }
            let memory = SystemMemory.read()
            let disk = DiskSpace.read()
            DispatchQueue.main.async {
                self.memory = memory
                self.disk = disk
                self.changed?()
                SamplingTrace.end(freshTrace)
            }
            if limitsEnabled { self.checkClaudeSignIn(now: date) }
            for event in pressureEvents { self.notePressure(event.pressure, disk: disk, at: event.at) }
            let plan = SamplePlan.decide(now: date, lastRecordedAt: self.lastRecordedAt,
                                         recordedPressure: self.recordedPressure, notedPressure: self.notedPressure,
                                         freshPressure: memory.pressure,
                                         historyEnabled: historyEnabled, detailed: detailed,
                                         agentsVisible: agentsVisible, lastAgentScanAt: self.lastAgentScanAt,
                                         limitsEnabled: limitsEnabled, lastLimitsPollAt: self.lastQuotaFetchAt,
                                         limitsPollInFlight: self.quotaFetchInFlight)
            var processes: [ProcessMemory] = []
            var apps: [AppMemory] = []
            var unattributed: UnattributedMemory?
            if plan.notePressure { self.notePressure(memory.pressure, disk: disk, at: date) }
            if plan.enumerateApps {
                let identities = Self.identities()
                processes = ProcessMemory.read()
                apps = AppGrouping.group(apps: identities, processes: processes)
                if detailed { unattributed = AppGrouping.unattributed(apps: identities, processes: processes) }
            }
            var trends: TrendSummary?
            var historyError: String?
            if plan.record {
                let recordTrace = SamplingTrace.begin("history.record")
                self.lastRecordedAt = date
                self.recordedPressure = memory.pressure
                self.notedPressure = memory.pressure
                do {
                    trends = try self.withHistory { try $0.record(memory: memory, apps: ObservedApp.from(apps), disk: disk, at: date) }
                } catch { historyError = error.localizedDescription }
                SamplingTrace.end(recordTrace)
            }
            var agentSnapshot: AgentSnapshot?
            var agentBurn: [HourBurn]?
            var agentError: String?
            if plan.scanAgents {
                let result = self.scanAgents(now: date, historyEnabled: historyEnabled, disk: disk)
                agentSnapshot = result.snapshot; agentBurn = result.burn; agentError = result.error
            }
            if plan.measureFootprints, let latest = agentSnapshot ?? self.lastAgentSnapshot {
                agentSnapshot = latest.withFootprints(processes)
            }
            if plan.pollLimits { self.pollQuotas(now: date) }
            DispatchQueue.main.async {
                self.busy = false
                if plan.record {
                    self.recordError = historyError
                    if let trends { self.trends = trends }
                }
                let agentErrorChanged = plan.scanAgents && agentError != self.agentSaveError
                if plan.scanAgents { self.agentSaveError = agentError }
                if plan.record || agentErrorChanged { self.historyError = self.recordError ?? self.agentSaveError }
                if plan.enumerateApps && self.detailed {
                    // Keep controls still while users interact with the panel.
                    let oldOrder = self.order
                    self.order = oldOrder.filter { id in apps.contains { $0.id == id } }
                    self.order.append(contentsOf: apps.map(\.id).filter { !self.order.contains($0) })
                    let ranks = Dictionary(self.order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                    self.apps = apps.sorted { ranks[$0.id, default: 0] < ranks[$1.id, default: 0] }
                    if let unattributed { self.unattributed = unattributed }
                    self.loading = false
                    self.pending.formIntersection(Set(apps.map(\.id)))
                    if let trace = self.panelOpenTrace { SamplingTrace.end(trace); self.panelOpenTrace = nil }
                }
                if let agentSnapshot { self.agents = agentSnapshot }
                if let agentBurn { self.agentBurn = agentBurn }
                SamplingTrace.end(fullTrace)
                if self.samplePending {
                    self.samplePending = false
                    self.sample()
                }
            }
        }
    }
    /// Screenshot-only: the demo monitor with no quota readings yet.
    func clearQuotasForScreenshots() {
        guard isPreview else { return }
        quotas = []
    }
    @objc private func sleep() { sleeping = true; samplePending = false; timer?.cancel(); timer = nil }
    @objc private func wake() { sleeping = false; schedule() }
    @objc private func appsChanged() { if detailed { sample() } }
    @objc private func menuStarted() { menuTracking = true }
    @objc private func menuEnded() { menuTracking = false }

    func quit(_ row: AppMemory, force: Bool = false) {
        guard !isPreview else { return }
        if force {
            alertVisible = true
            let alert = NSAlert()
            alert.messageText = "Force quit \(row.app.name)?"
            alert.informativeText = "Unsaved changes may be lost."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Force Quit")
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            alertVisible = false
            guard response == .alertSecondButtonReturn else { return }
        }
        guard AppTermination.request(row.app, force: force) else {
            recordEvent("quit-rejected", app: row.app.name, detail: "Application closed, refused, or identity changed.")
            message = "Couldn't quit \(row.app.name). It may have already closed or refused the request."
            refresh()
            return
        }
        pending.insert(row.id)
        recordEvent(force ? "force-quit-requested" : "quit-requested", app: row.app.name, detail: "macOS accepted the request.")
        message = "\(force ? "Force quitting" : "Quitting") \(row.app.name)…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.pending.remove(row.id)
            if AppTermination.resolve(row.app) != nil {
                self.recordEvent("still-open", app: row.app.name, detail: "Still running five seconds after the quit request.")
                self.message = "\(row.app.name) is still open. Check for a save dialog, or use Force Quit in its menu."
            } else {
                self.recordEvent("exit-observed", app: row.app.name, detail: "Original application instance is no longer running.")
                self.message = nil
            }
            self.sample()
        }
    }

    /// Queue-confined; the caller (`SamplePlan`) owns the throttle. With
    /// history on, sessions/offsets/identities/usage advance only if they
    /// commit together — on failure (or a nearly full disk) the previous
    /// state stays, burn isn't merged, and the next scan re-reads the same
    /// bytes. Nothing commits until persisted state has loaded: committing
    /// state rebuilt from zero offsets would replace the saved sessions and
    /// add their tails to agent_usage a second time.
    private func scanAgents(now: Date, historyEnabled: Bool, disk: DiskSpace) -> (snapshot: AgentSnapshot, burn: [HourBurn], error: String?) {
        let trace = SamplingTrace.begin("agent.scan")
        defer { SamplingTrace.end(trace) }
        lastAgentScanAt = now
        let loadError = loadAgentStateIfNeeded(now: now)
        let scan = agentScanner.scan(now: now, previousSessions: agentSessions, offsets: agentOffsets,
                                     identities: agentIdentities, burn: agentBurnBuckets)
        lastAgentSnapshot = scan.snapshot
        if historyEnabled, loadError == nil {
            do {
                try withHistory {
                    try $0.commitAgentScan(sessions: scan.sessions, offsets: scan.offsets,
                                           identities: scan.identities, usage: scan.usage, disk: disk)
                }
            } catch {
                return (scan.snapshot, agentBurnBuckets, "Couldn't save agent sessions: \(error.localizedDescription)")
            }
        }
        // Unloaded state advances in memory only, as with history off, for
        // display; the next successful load replaces all of it.
        agentSessions = scan.sessions
        agentOffsets = scan.offsets
        agentIdentities = scan.identities
        mergeAgentBurn(scan.usage, now: now)
        // A blocked move already explains itself.
        let error = historyEnabled ? loadError.map { historyMoveBlocked ? $0 : "Couldn't load saved agent sessions, so they aren't being saved: \($0)" } : nil
        return (scan.snapshot, agentBurnBuckets, error)
    }

    /// Queue-confined. Loads persisted agent state once; nil on success (or
    /// already loaded), else the error. Marked loaded only when the store
    /// opened and every load succeeded, so a busy or unreadable database is
    /// retried on the next scan instead of being taken as empty.
    private func loadAgentStateIfNeeded(now: Date) -> String? {
        guard !agentStateLoaded else { return nil }
        do {
            (agentSessions, agentOffsets, agentIdentities, agentBurnBuckets) = try withHistory { store in
                (try store.loadAgentSessions(), try store.loadScanOffsets(), try store.loadScanIdentities(),
                 try store.loadAgentUsage(since: now.addingTimeInterval(-Self.burnWindow)))
            }
            agentStateLoaded = true
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Queue-confined. Folds one scan's partial buckets into the 48h window:
    /// same-hour buckets sum per kind, expired hours drop, order stays
    /// ascending. Burn merges whether or not history persists it — the chart
    /// shows live usage either way.
    private func mergeAgentBurn(_ usage: [HourBurn], now: Date) {
        // Truncate like loadAgentUsage so the boundary bucket is kept.
        let cutoff = Date(timeIntervalSince1970: ((now.timeIntervalSince1970 - Self.burnWindow) / 3600).rounded(.down) * 3600)
        for bucket in usage {
            if let index = agentBurnBuckets.firstIndex(where: { $0.hour == bucket.hour }) {
                for (kind, tokens) in bucket.tokens { agentBurnBuckets[index].tokens[kind, default: 0] += tokens }
                for (kind, cost) in bucket.cost { agentBurnBuckets[index].cost[kind, default: 0] += cost }
            } else {
                agentBurnBuckets.append(bucket)
            }
        }
        agentBurnBuckets = agentBurnBuckets.filter { $0.hour >= cutoff }.sorted { $0.hour < $1.hour }
    }

    /// Queue-confined. Show the cached readings until a poll lands.
    private func loadQuotaCache() {
        let cached = QuotaCache.load(Self.quotaCacheURL)
        guard !cached.isEmpty else { return }
        DispatchQueue.main.async {
            if self.quotas.isEmpty && AppPreferences.shared.limitsEnabled { self.quotas = cached }
        }
    }

    /// Queue-confined; callers gate on `QuotaPolicy.shouldPoll` (Limits on,
    /// once per interval). Spawns the poll only when a provider's credentials
    /// exist on disk — a machine with no agent CLIs signs in to nothing and
    /// calls nothing. Results merge over what's shown on main (a failed source
    /// keeps its last good windows) and the merged set is cached for instant
    /// display after relaunch. With no sign-in left (signed out, or Keychain
    /// use turned off when that was the only one) the card, the cache file
    /// and what the sources remember are cleared, as when Limits goes off.
    private func pollQuotas(now: Date) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let present = !QuotaSources.credentialed(home: home).isEmpty
        DispatchQueue.main.async { self.refreshingLimits = present }
        guard present else {
            guard !quotasClearedForNoSignIn else { return }
            quotasClearedForNoSignIn = true
            // No poll is in flight (`shouldPoll`), so its save has already
            // run on this queue and nothing can land after this clean-up.
            DispatchQueue.main.async { self.quotas = []; self.pace = QuotaPace() }
            forgetQuotas()
            return
        }
        quotasClearedForNoSignIn = false
        quotaFetchInFlight = true
        lastQuotaFetchAt = now
        Task.detached { [weak self] in
            // A forget from switching Limits off must not run during this fetch.
            await QuotaSources.forgettingFinished()
            let keychainForgets = QuotaSources.keychainForgetCount
            let fetched = await QuotaFetcher.fetchAll(home: home)
            // The sign-ins can go while the fetch runs; don't show or cache
            // a reading whose sign-in is gone, or anything when none is left.
            let remaining = QuotaSources.credentialed(home: home)
            let offered = QuotaMerge.keep(fetched, stillOfferedBy: remaining)
            let stillPresent = !remaining.isEmpty
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Keychain use was turned off while this poll ran (the switch
                // is handled on main, like this landing): its Claude Code
                // reading may be a Keychain one. The poll that follows the
                // switch shows what a file sign-in gives.
                let readings = QuotaSources.keychainForgetCount == keychainForgets ? offered
                    : offered.filter { $0.id != QuotaSources.claudeCodeReadingID }
                // Limits was turned off while this poll ran: drop it.
                var merged: [QuotaReading]?
                if AppPreferences.shared.limitsEnabled {
                    if stillPresent {
                        let fresh = QuotaMerge.merge(previous: self.quotas, fresh: readings)
                        self.pace.record(fresh)
                        self.quotas = fresh
                        merged = fresh
                    } else {
                        self.quotas = []
                        self.pace = QuotaPace()
                    }
                }
                let signInsGone = !stillPresent
                // Enqueued here, on main, where `limitsChanged` enqueues too:
                // the queue then runs this save and a switch-off's cleanup
                // in the order they happened, so a save can't follow it.
                // nil (Limits off, or no sign-in left) deletes the cache
                // and forgets again instead.
                self.quotaFetchFinished(merged, signInsGone: signInsGone)
            }
        }
    }
    /// Main thread. Keychain use was turned off and the Claude Code reading
    /// on the card may have been fetched with the Keychain token: it leaves
    /// the card and the cache file now. Otherwise a file sign-in that is
    /// expired would keep those values on screen, dimmed, under its error.
    /// Enqueued from main, so it keeps its place among the polls' saves.
    func dropClaudeCodeReading() {
        guard !isPreview else { return }
        let id = QuotaSources.claudeCodeReadingID
        quotas.removeAll { $0.id == id }
        queue.async { [weak self] in self?.savedQuotaCaches.forEach { QuotaCache.drop([id], at: $0) } }
    }
    /// Queue-confined. Limits is off or no sign-in is left: delete the cached
    /// readings and drop what the sources hold in memory (cached token, last
    /// good readings). The next poll waits for that to finish.
    private func forgetQuotas() {
        savedQuotaCaches.forEach(QuotaCache.remove)
        QuotaSources.startForgettingCredentials()
    }
    /// Queue-confined. Every file that can hold saved readings: the cache,
    /// and while the move out of the legacy folder is blocked the copy an
    /// earlier build left there. That copy isn't shown or written, but
    /// "no saved readings" has to hold for it too; the move would otherwise
    /// bring it back at a later launch.
    private var savedQuotaCaches: [URL] {
        [Self.quotaCacheURL] + (historyMoveBlocked ? [HistoryStore.legacyQuotaCache()].compactMap { $0 } : [])
    }
    /// Queue-confined. After a Claude credential failure, a changed sign-in
    /// file or Keychain item (modification dates only, never the secret)
    /// replaces the stale error with "refreshing" and polls right away.
    private func checkClaudeSignIn(now: Date) {
        guard !quotaFetchInFlight else { return }
        let elapsed = now.timeIntervalSince(lastSignInCheckAt)
        guard elapsed < 0 || elapsed >= 60 else { return }
        lastSignInCheckAt = now
        guard QuotaSources.claudeSignInChanged() else { return }
        lastQuotaFetchAt = .distantPast
        DispatchQueue.main.async {
            guard AppPreferences.shared.limitsEnabled else { return }
            self.quotas = QuotaSources.markClaudeSignInChanged(self.quotas)
        }
    }
    /// Main thread; continues on `queue`: cache the merged set, then allow
    /// the next poll. `merged` is nil when Limits was off, or no sign-in was
    /// left, as the poll landed: nothing is written, and whatever the poll
    /// put back in the sources' memory is forgotten again. With no sign-in
    /// left, the next sample looks for one again instead of in 15 minutes.
    private func quotaFetchFinished(_ merged: [QuotaReading]?, signInsGone: Bool) {
        refreshingLimits = false
        queue.async { [weak self] in
            guard let self else { return }
            if let merged { QuotaCache.save(merged, to: Self.quotaCacheURL) } else { self.forgetQuotas() }
            if signInsGone {
                self.quotasClearedForNoSignIn = true
                self.lastQuotaFetchAt = .distantPast
            }
            self.quotaFetchInFlight = false
        }
    }

    /// Queue-confined. Every use of history goes through here. While the
    /// legacy move is blocked it throws `MoveBlocked` without touching disk:
    /// opening would create a history.sqlite in the new folder, and the move
    /// never replaces one, so the old history would stay behind for good.
    @discardableResult
    private func withHistory<T>(_ body: (HistoryStore) throws -> T) throws -> T {
        if historyMoveBlocked { throw HistoryStore.MoveBlocked() }
        return try history.use(body)
    }

    /// Queue-confined. A change that can't be saved is dropped; the next
    /// record reports what is wrong with history.
    private func notePressure(_ pressure: Pressure, disk: DiskSpace, at date: Date) {
        guard pressure != .unknown, pressure != notedPressure else { return }
        notedPressure = pressure
        try? withHistory { try $0.notePressure(pressure, disk: disk, at: date) }
    }

    private func recordEvent(_ kind: String, app: String, detail: String) {
        guard historyEnabled else { return }
        queue.async { [weak self] in
            do {
                guard let self else { return }
                try self.withHistory { try $0.event(kind: kind, app: app, detail: detail) }
            } catch { DispatchQueue.main.async { self?.historyError = error.localizedDescription } }
        }
    }
    /// log.md is otherwise rewritten at most every 15 minutes; bring it
    /// current before showing it.
    func openLog() {
        let url = HistoryStore.defaultDirectory.appendingPathComponent("log.md")
        queue.async { [weak self] in
            if let self {
                do { try self.withHistory { try $0.refreshLog(now: Date()) } }
                catch let error as HistoryStore.MoveBlocked {
                    // There is no log in the new folder yet; say why instead.
                    DispatchQueue.main.async { self.historyError = error.localizedDescription }
                    return
                } catch {}
            }
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
    }
    /// App quit: bring log.md current, waiting at most `timeout` (the queue
    /// may be mid-scan; the write is atomic either way).
    func refreshLogBeforeQuit(timeout: TimeInterval = 1) {
        guard !isPreview, historyEnabled else { return }
        let done = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            try? self?.history.current?.refreshLog(now: Date())
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }
    func revealHistory() { NSWorkspace.shared.open(HistoryStore.defaultDirectory) }
    func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
    /// App icons don't change during a launch; resolve once per bundle path.
    func icon(for app: AppIdentity) -> NSImage? {
        let key = app.bundlePath.isEmpty ? "name:\(app.name)" : app.bundlePath
        if let cached = iconCache[key] { return cached }
        let icon: NSImage?
        if isPreview, let identifier = app.bundleIdentifier,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSRunningApplication(processIdentifier: app.pid)?.icon
        }
        iconCache[key] = icon
        return icon
    }

    /// Sizes are cached and only stale past a day, so opening the storage view
    /// doesn't cost I/O unless it wants to.
    var consumersStale: Bool { !isPreview && (consumers.scannedAt.map { Date().timeIntervalSince($0) > 86400 } ?? true) }

    func rescanConsumers() {
        guard !isPreview else { return }
        guard consumerScanText == nil else { return }
        consumerScanText = "Starting…"
        let scanner = ConsumerScanner()
        self.scanner = scanner
        scanQueue.async { [weak self] in
            let result = scanner.scan { done, total in
                DispatchQueue.main.async { self?.consumerScanText = "Scanning \(done) of \(total) locations…" }
            }
            guard let self else { return }
            if result.cancelled {
                DispatchQueue.main.async { self.consumerScanText = nil }
                return
            }
            self.queue.async {
                do {
                    try self.withHistory { try $0.saveConsumers(result.consumers, localSnapshots: result.localSnapshots) }
                    let scan = (try? self.withHistory { try $0.loadConsumers() }) ?? ConsumerScan()
                    let summary = try? self.withHistory { try $0.summary() }
                    DispatchQueue.main.async {
                        self.consumers = scan
                        if let summary { self.trends = summary }
                        self.consumerScanText = nil
                    }
                } catch {
                    DispatchQueue.main.async { self.consumerScanText = nil; self.historyError = error.localizedDescription }
                }
            }
        }
    }
    func cancelConsumerScan() { scanner?.cancel() }

    func archiveHistory() {
        alertVisible = true
        let alert = NSAlert()
        alert.messageText = "Archive current history?"
        alert.informativeText = "The database and log will be kept in an Archives folder. Headroom will start a fresh baseline."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Archive")
        let result = alert.runModal()
        alertVisible = false
        guard result == .alertSecondButtonReturn else { return }
        queue.async { [weak self] in
            do {
                guard let self else { return }
                if self.historyMoveBlocked { throw HistoryStore.MoveBlocked() }
                try self.history.archive()
                self.lastRecordedAt = .distantPast
                // The new database has no storage scan yet; don't keep showing the archived one.
                DispatchQueue.main.async { self.trends = TrendSummary(); self.consumers = ConsumerScan(); self.sample() }
            } catch { DispatchQueue.main.async { self?.historyError = error.localizedDescription } }
        }
    }

    func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval {
                message = "Allow Headroom in System Settings → General → Login Items."
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch { message = "Couldn't change launch at login: \(error.localizedDescription)" }
    }
}
