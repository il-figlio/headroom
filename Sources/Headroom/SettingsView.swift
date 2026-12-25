import AppKit
import SwiftUI
import HeadroomCore

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, limits, history, updates, about
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return "General"
        case .limits: return "Limits"
        case .history: return "History"
        case .updates: return "Updates"
        case .about: return "About"
        }
    }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .limits: return "speedometer"
        case .history: return "clock.arrow.circlepath"
        case .updates: return "arrow.down.circle"
        case .about: return "info.circle"
        }
    }
}

/// Which tab Settings shows; the panel can open it straight to Limits.
final class SettingsRouter: ObservableObject {
    @Published var tab: SettingsTab = .general
}

struct SettingsView: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var router: SettingsRouter
    var embedded = false

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar-style tabs, like the system's own settings windows.
            HStack(spacing: 4) {
                ForEach(Array(SettingsTab.allCases.enumerated()), id: \.element) { index, tab in
                    TabButton(tab: tab, selected: router.tab == tab) { router.tab = tab }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }.padding(.top, 10).padding(.bottom, 6)
            Divider()
            Group {
                switch router.tab {
                case .general: GeneralSettings(monitor: monitor, showAbout: { router.tab = .about })
                case .limits: LimitsSettings(monitor: monitor)
                case .history: HistorySettings(monitor: monitor)
                case .updates: UpdateSettings(monitor: monitor, updater: monitor.updater)
                case .about: ScrollView { AboutView() }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: embedded ? nil : 520, height: embedded ? nil : 540)
    }
}

private struct TabButton: View {
    let tab: SettingsTab
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: tab.symbol).font(.system(size: 18)).frame(height: 22)
                Text(tab.title).font(.system(size: 11))
            }
            .frame(width: 72, height: 50)
            .foregroundStyle(selected ? Color.primary : Palette.secondaryText)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.10))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(tab.title)
    }
}

/// Small grey explanation under a control.
private struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct GeneralSettings: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var widgets = PanelWidgets.shared
    @ObservedObject var preferences = AppPreferences.shared
    var showAbout: () -> Void

    var body: some View {
        Form {
            Section {
                Picker("Show Headroom in", selection: $monitor.placement) {
                    ForEach(Placement.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                }
                Toggle("Open at login", isOn: Binding(get: { monitor.loginEnabled }, set: { _ in monitor.toggleLogin() }))
            } footer: {
                Caption("Automatic uses the notch when available, otherwise the menu bar. Dock opens Monitor when you click Headroom’s app icon.")
            }
            Section {
                Toggle("Memory", isOn: widgets.widgetBinding(.memory))
                Toggle("Disk", isOn: widgets.widgetBinding(.disk))
                Toggle("Favorites dock", isOn: widgets.widgetBinding(.favorites))
                Toggle(isOn: widgets.widgetBinding(.agents)) {
                    Text("Agents")
                    Text("Reads local coding-agent transcripts (Claude Code, Codex and others), read-only.")
                }
                // Reads as off while Limits itself is off, whatever the card setting.
                Toggle(isOn: preferences.limitsEnabled ? widgets.widgetBinding(.quota) : .constant(false)) {
                    Text("Limits")
                    Text(preferences.limitsEnabled ? "Plan usage for your signed-in tools." : "Turn on Limits in the Limits tab first.")
                }.disabled(!preferences.limitsEnabled)
            } header: { Text("Panel cards") }
            Section {
                Toggle(isOn: preferences.colorBlindBinding) {
                    Text("Colour-blind colours")
                    Text("Use the Okabe–Ito palette for status indicators and warnings.")
                }
            }
            Section {
                HStack {
                    Text("Headroom \(AppBrand.fullVersion)").foregroundStyle(.secondary)
                    Spacer()
                    Button("About Headroom", action: showAbout)
                }
            }
        }.formStyle(.grouped)
    }
}

private struct LimitsSettings: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var preferences = AppPreferences.shared
    @State private var detected: QuotaSources.Detected?
    @State private var installs: [AgentInstalls.Found] = []
    @State private var copied = false
    @State private var connecting = false
    @State private var connectProblem: String?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: preferences.limitsBinding) {
                    Text("Show plan limits")
                    Text("Codex and Claude usage windows, checked every \(Int(QuotaPolicy.interval / 60)) minutes.")
                }
            } footer: {
                Caption("When on, Headroom reads the sign-ins these tools saved on this Mac and asks the providers how much of your plan is used. These usage endpoints are unofficial and may change or stop working. Headroom never shows, copies, refreshes or writes your tokens.")
            }
            if preferences.limitsEnabled, monitor.quotas.contains(where: { !$0.windows.isEmpty }) {
                Section {
                    ForEach(monitor.quotas.filter { !$0.windows.isEmpty }) { reading in
                        windowPicker(reading)
                    }
                } header: {
                    Text("Show in Monitor")
                } footer: {
                    Caption("Choose one or more limits per account. Automatic shows the highest percentage used. Click Limits in Monitor to see every window. Turning off Limits clears these choices.")
                }
            }
            Section {
                if !preferences.limitsEnabled {
                    // Off means off: not even a check for which sign-ins exist.
                    Text("Turn on Limits to see which sign-ins Headroom found.").foregroundStyle(.secondary)
                } else if let detected {
                    if detected.names.isEmpty && unconnected(detected).isEmpty {
                        Text("No supported sign-ins found").foregroundStyle(.secondary)
                    } else {
                        ForEach(detected.names, id: \.self) { name in
                            Label(name, systemImage: "person.crop.circle").accessibilityLabel("Sign-in found: \(name)")
                        }
                    }
                    if detected.claudeCodeHidden {
                        Text("Claude Code's own sign-in isn't shown while Ante accounts are in use.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(unconnected(detected), id: \.self) { note in
                        Label { Text(note).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle") }
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            } header: {
                Text("Sign-ins on this Mac")
            } footer: {
                Caption("While Limits is on, Headroom finds these by checking which sign-in files and agent tools exist, without opening or running them. It reads the login Keychain only after you press Connect below. While Limits is off, it doesn't look for sign-ins at all.")
            }
            if preferences.limitsEnabled, let detected, !detected.claudeCodeHidden {
                if showsConnect(detected) { connectSection }
                anteSection
            }
            Section {
                Link("How Headroom handles your data", destination: AppBrand.privacyURL)
            }
        }.formStyle(.grouped)
            // Re-detect when either switch changes what may be checked.
            .task(id: [preferences.limitsEnabled, preferences.claudeCodeConnected]) { await detect() }
    }

    private func windowPicker(_ reading: QuotaReading) -> some View {
        let labels = reading.windows.map(\.label)
        let pins = labels.filter { preferences.pinnedLimits[reading.id]?.contains($0) == true }
        return LabeledContent(QuotaDisplay.accountName(reading)) {
            Menu {
                Button("Automatic") { preferences.pinLimits([], for: reading.id) }
                Divider()
                ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                    Toggle(label, isOn: Binding(get: { pins.contains(label) }, set: { on in
                        preferences.pinLimits(on ? pins + [label] : pins.filter { $0 != label }, for: reading.id)
                    }))
                }
            } label: {
                Text(pins.isEmpty ? "Automatic" : pins.joined(separator: ", ")).lineLimit(1)
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: 205, alignment: .trailing)
        }
    }

    /// Claude Code keeps its sign-in in the Keychain. Offered when Claude Code
    /// is installed without a sign-in file, or once connected (to disconnect).
    private func showsConnect(_ detected: QuotaSources.Detected) -> Bool {
        preferences.claudeCodeConnected
            || installs.contains { $0.tool == .claudeCode } && !detected.names.contains { $0.contains("Claude Code — file") }
    }

    /// The only place Headroom asks macOS for Claude Code's Keychain sign-in.
    /// Background checks never show a Keychain prompt: they read the item only
    /// when macOS has already allowed Headroom, and otherwise ask to reconnect.
    @ViewBuilder private var connectSection: some View {
        Section {
            // Connected is shown only once the read has given a token, not
            // while macOS's sheet is still up.
            if preferences.claudeCodeConnected && !connecting {
                HStack {
                    Label("Claude Code connected", systemImage: "checkmark.circle")
                    Spacer()
                    Button("Disconnect") { connectProblem = nil; preferences.disconnectClaudeCode() }
                }
            } else {
                HStack {
                    Text("Show Claude Code's plan usage").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if connecting { ProgressView().controlSize(.small) }
                    Button("Connect Claude Code…") {
                        connecting = true; connectProblem = nil
                        Task { @MainActor in
                            connectProblem = await preferences.connectClaudeCode()
                            connecting = false
                        }
                    }.disabled(connecting)
                }
                Text("macOS will ask whether Headroom may use Claude Code's saved sign-in. Choose Always Allow so Headroom can keep checking in the background; with Allow, it asks you to connect again when Claude Code renews its sign-in.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let connectProblem {
                Label { Text(connectProblem).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.callout).foregroundStyle(.orange)
            }
        } header: {
            Text("Claude Code")
        } footer: {
            Caption("Headroom reads Claude Code's \"Claude Code-credentials\" Keychain item only after you press Connect, uses it only to ask Anthropic for your plan usage, and never shows, copies, refreshes or writes it.")
        }
    }

    private var anteInstalled: Bool { installs.contains { $0.tool == .ante && $0.command != nil } }

    /// Ante signs in to Claude on its own and reports usage through
    /// `ante usage`, so Headroom never needs the Keychain for it.
    @ViewBuilder private var anteSection: some View {
        Section {
            if anteInstalled {
                Text("Ante is installed. Run `ante` in Terminal, type /providers, and sign in to Anthropic Subscription. Headroom shows each account on its next check.")
                    .font(.callout)
            } else {
                Text("Ante signs in to your Claude plan itself and reports its usage, so Headroom never reads the Keychain. It also shows separate rows for accounts such as Personal and Work.")
                    .font(.callout)
                HStack {
                    Text(AgentInstalls.anteInstallCommand).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AgentInstalls.anteInstallCommand, forType: .string)
                        copied = true
                    }
                }
                .accessibilityElement(children: .combine)
                Text("Paste it into Terminal, then run `ante`, type /providers, and sign in to Anthropic Subscription.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Link("About Ante", destination: AgentInstalls.anteURL)
        } header: {
            Text("Claude usage without the Keychain")
        }
    }

    /// Agents found on this Mac whose usage isn't shown, with the next step.
    private func unconnected(_ detected: QuotaSources.Detected) -> [String] {
        let tools = Set(installs.map(\.tool))
        var notes: [String] = []
        if tools.contains(.claudeCode), !detected.names.contains(where: { $0.hasPrefix("Claude") }) {
            if !preferences.claudeCodeConnected || connecting {
                notes.append("Claude Code is installed. Its sign-in is in the Keychain: press Connect below, or use Ante to show Claude usage without the Keychain.")
            }
        }
        if tools.contains(.codex), !detected.names.contains("Codex") {
            notes.append("Codex is installed but not signed in. Run `codex` once to show its plan usage.")
        }
        return notes
    }

    /// Looks for sign-ins only while Limits is on (screenshot mode, which
    /// reports Limits as on, shows demo names instead).
    private func detect() async {
        guard preferences.limitsEnabled else { detected = nil; return }
        if ScreenshotExport.active {
            detected = .init(names: ["Codex", "Claude (Ante: personal, work)"], claudeCodeHidden: true)
            return
        }
        let (found, agents) = await Task.detached(priority: .utility) { (QuotaSources.detect(), AgentInstalls.detect()) }.value
        // Limits may have been turned off while the check ran.
        guard !Task.isCancelled, preferences.limitsEnabled else { return }
        detected = found
        installs = agents
    }
}

private struct HistorySettings: View {
    @ObservedObject var monitor: MemoryMonitor

    var body: some View {
        Form {
            Section {
                Toggle("Keep history", isOn: $monitor.historyEnabled)
            } footer: {
                Caption("About one reading a minute, kept for 30 days in ~/Library/Application Support/org.headroom.app. It stays on this Mac. With history off, the live readings still work.")
            }
            if let problem = monitor.historyProblem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            if let notice = monitor.damagedHistoryNotice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    HStack {
                        Button("Show in Finder") { monitor.revealDamagedHistory() }
                        Button("Dismiss") { monitor.dismissDamagedHistory() }
                    }
                }
            }
            Section {
                row("Trends & recommendations", button: "Open") { monitor.pane = .trends }
                row("Plain-text log (log.md)", button: "Open") { monitor.openLog() }
                row("History folder", button: "Show in Finder") { monitor.revealHistory() }
                row("Start a fresh baseline", button: "Archive…") { monitor.archiveHistory() }
            }
        }.formStyle(.grouped)
    }

    private func row(_ title: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button(button, action: action).accessibilityLabel("\(button) \(title)")
        }
    }
}

private struct UpdateSettings: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var updater: UpdateChecker

    var body: some View {
        Form {
            Section {
                Toggle("Check for updates automatically", isOn: Binding(get: { updater.automaticChecks }, set: updater.setAutomaticChecks))
                Toggle("Download and install updates automatically", isOn: Binding(get: { updater.automaticInstalls }, set: updater.setAutomaticInstalls))
                    .disabled(!updater.automaticChecks)
            } footer: {
                Caption("Updates are signed and verified before they're installed. Headroom may quit and relaunch itself to finish an update.")
            }
            Section {
                HStack {
                    Text(AppBrand.versionLine).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Now") { monitor.checkForUpdates?() }.disabled(!updater.canCheck)
                }
            }
        }.formStyle(.grouped)
    }
}
