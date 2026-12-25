import AppKit
import SwiftUI
import HeadroomCore

enum PanelMetrics {
    static let width: CGFloat = 400
    static let screenMargin: CGFloat = 24
    static func setScreen(_ screen: NSScreen?) {
        PanelWidgets.shared.setScreenLimit(screen.map { $0.visibleFrame.height - screenMargin })
    }
    static func size() -> NSSize {
        let widgets = PanelWidgets.shared
        var height: CGFloat = 354
        if widgets.isVisible(.favorites), !FavoritesStore.shared.items.isEmpty { height += 48 }
        if widgets.isVisible(.memory) || widgets.isVisible(.disk) { height += 150 }
        if widgets.isVisible(.agents) { height += 134 }
        if widgets.isVisible(.quota), AppPreferences.shared.limitsEnabled {
            let extraRows = AppPreferences.shared.pinnedLimits.values.reduce(0) { $0 + max(0, $1.count - 1) }
            height += 158 + CGFloat(extraRows) * 28
        }
        return NSSize(width: width, height: min(height, widgets.screenLimit ?? 780))
    }
}

private struct CardsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

struct PanelView: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var widgets = PanelWidgets.shared
    @ObservedObject private var preferences = AppPreferences.shared
    var close: () -> Void
    var isNotch = false
    var pin: () -> Void = {}
    enum Card: String, CaseIterable { case memory, disk, agents, limits }
    @State var expanded: Set<Card> = []
    @State private var cardsHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = ""

    private var filteredApps: [AppMemory] {
        monitor.apps.filter { search.isEmpty || $0.app.name.localizedCaseInsensitiveContains(search) }
    }
    /// Largest measured footprint; scales the quiet per-row memory bars.
    private var maxAppBytes: UInt64 { monitor.apps.compactMap(\.bytes).max() ?? 0 }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                BrandIcon(size: 26)
                Text("Headroom").font(.system(size: 14, weight: .semibold))
                Spacer()
                Menu {
                    Button("About Headroom") { settings(.about) }
                    Button("Settings") { monitor.pane = .settings }
                    Divider()
                    Menu("Widgets") {
                        ForEach(PanelWidgets.Widget.allCases) { widget in
                            if widget == .quota && !preferences.limitsEnabled {
                                // Limits is an opt-in that reads sign-ins; turning
                                // it on happens in Settings, with the explanation.
                                Button("Turn On Limits…") { settings(.limits) }
                            } else {
                                Toggle(widget.title, isOn: widgets.widgetBinding(widget))
                            }
                        }
                    }
                    Picker("Position", selection: $monitor.placement) {
                        ForEach(Placement.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                    }
                    Button(monitor.loginEnabled ? "Disable launch at login" : "Launch at login") { monitor.toggleLogin() }
                    Divider()
                    Button("Trends & recommendations") { monitor.pane = .trends }
                    Button("Open log.md") { monitor.openLog() }
                    Button(monitor.historyEnabled ? "Pause history" : "Resume history") { monitor.historyEnabled.toggle() }
                    Button("Archive history…") { monitor.archiveHistory() }
                    Divider()
                    UpdatesMenu(updater: monitor.updater, check: { monitor.checkForUpdates?() })
                    Button("Open Activity Monitor") { monitor.openActivityMonitor?() }
                    Button("Quit Headroom") { NSApp.terminate(nil) }
                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Headroom settings")
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(Palette.secondaryText).help("Close panel")
                    .accessibilityLabel("Close panel")
            }.padding(.horizontal, 16).frame(height: 54)
            // Persistent pane tabs, directly below the title: Monitor (the
            // default), Trends and Settings. All three labels stay visible
            // and each pane is always one click away; clicking the active
            // tab keeps it selected.
            paneTabs
                .padding(.horizontal, 16).padding(.bottom, 12)
            if monitor.pane != .monitor {
                // The drawer replaces the whole area below the header, so the
                // cards and the app list are never on screen with it: only one
                // scroller is visible at a time.
                VStack(spacing: 0) {
                    if monitor.pane == .settings {
                        SettingsView(monitor: monitor, router: monitor.settings, embedded: true)
                    } else {
                        HistoryView(monitor: monitor, compact: true)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .clipped()
                .transition(.opacity)
            } else {
                ScrollView {
                    overview.background(GeometryReader { geo in
                        Color.clear.preference(key: CardsHeightKey.self, value: geo.size.height)
                    })
                }
                .scrollIndicators(.hidden)
                .frame(height: min(cardsHeight ?? .infinity, availableCardHeight))
                .clipped()
                .onPreferenceChange(CardsHeightKey.self) { height in
                    guard let height else { return }
                    withAnimation(cardsHeight == nil || reduceMotion ? nil : .easeInOut(duration: 0.18)) { cardsHeight = height }
                }
                appList
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: monitor.pane)
        .onChange(of: monitor.pane) { _ in pin() }
        .frame(width: PanelMetrics.width, height: PanelMetrics.size().height, alignment: .top)
        .id(preferences.colorBlindColors)
        .background(isNotch ? Color(white: 0.055) : Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(isNotch ? .dark : nil)
        .onDisappear { expanded.removeAll(); search = "" }
        .onExitCommand(perform: close)
    }

    private var availableCardHeight: CGFloat {
        // Only shown in the Monitor pane, where the drawer is closed.
        // 54 pt header + 45 pt pane tabs row (27 pt segments in a 3 pt
        // padded track, then a 12 pt gap).
        let height = PanelMetrics.size().height
        let apps = 80 + min(136, height * 0.16) + (monitor.message == nil ? 0 : 48)
        return max(0, height - 99 - apps)
    }

    private func toggle(_ card: Card) {
        pin()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            expanded.formSymmetricDifference([card])
        }
    }

    private func settings(_ tab: SettingsTab) {
        monitor.settings.tab = tab
        monitor.pane = .settings
    }

    /// The full-width segmented pane tabs, matching the reviewed layout:
    /// a track slightly darker than the panel, and a selected segment that
    /// stands out as a stronger fill with a crisp 1 px edge that keeps 3:1
    /// or better against the track. Clicking the active tab keeps it and
    /// the Settings subtab as they are.
    private var paneTabs: some View {
        HStack(spacing: 3) {
            paneTab(.monitor, title: "Monitor", symbol: "memorychip")
            paneTab(.trends, title: "Trends", symbol: "chart.xyaxis.line")
            paneTab(.settings, title: "Settings", symbol: "gearshape")
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.07)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("View")
    }

    private func paneTab(_ pane: MemoryMonitor.Pane, title: String, symbol: String) -> some View {
        let selected = monitor.pane == pane
        return Button { monitor.pane = pane } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                Text(title)
            }
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Color.primary : Palette.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 27)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.50), lineWidth: 1))
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var overview: some View {
        VStack(spacing: 9) {
            if widgets.isVisible(.favorites) { FavoritesDock().contextMenu { hideButton(.favorites) } }
            if widgets.isVisible(.memory) || widgets.isVisible(.disk) {
                HStack(alignment: .top, spacing: 8) {
                    if widgets.isVisible(.memory) { metric(.memory).contextMenu { hideButton(.memory) } }
                    if widgets.isVisible(.disk) { metric(.disk).contextMenu { hideButton(.disk) } }
                }
            }
            if widgets.isVisible(.agents) {
                AgentsCard(monitor: monitor, expanded: expanded.contains(.agents), toggle: { toggle(.agents) })
                    .contextMenu { hideButton(.agents) }
            }
            if widgets.isVisible(.quota), preferences.limitsEnabled {
                // Limit configuration lives in Settings; the card keeps
                // usage, refresh and row expansion only.
                QuotaCard(monitor: monitor, expandAll: expanded.contains(.limits), pin: pin)
                    .monitorTile().contextMenu { hideButton(.quota) }
            }
        }.padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func metric(_ target: Card) -> some View {
        let memory = target == .memory
        let valid = memory ? monitor.memory.valid : monitor.disk.valid
        let status = memory ? monitor.memory.pressure.title : monitor.disk.urgency.title
        let color = memory ? monitor.memory.pressure.color : monitor.disk.urgency.color
        return Button { toggle(target) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(memory ? "Memory" : "Disk free", systemImage: memory ? "memorychip" : "internaldrive")
                    Spacer()
                    DisclosureChevron(expanded: expanded.contains(target))
                }.font(.system(size: 12, weight: .medium))
                Text(valid ? MemoryFormat.compact(memory ? monitor.memory.used : monitor.disk.free) : "—")
                    .font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
                graph(memory).frame(height: 32)
                HStack(spacing: 5) {
                    Circle().frame(width: 6, height: 6)
                    Text(valid ? status : "Unavailable")
                }.font(.system(size: 11)).foregroundStyle(Color(nsColor: valid ? color : .secondaryLabelColor))
                if expanded.contains(target) {
                    resourceDetails(memory: memory).transition(.opacity)
                }
            }.monitorTile()
        }.buttonStyle(.plain).accessibilityValue(expanded.contains(target) ? "Expanded" : "Collapsed")
    }

    @ViewBuilder private func graph(_ memory: Bool) -> some View {
        let values = memory ? monitor.trends.points.map(\.usedGB) : monitor.trends.diskPoints.map(\.freeGB)
        if values.count > 1 {
            Sparkline(values: values, color: .primary.opacity(0.84)).accessibilityHidden(true)
        } else {
            Text(monitor.historyEnabled ? "Collecting history…" : "History paused").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func resourceDetails(memory: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            if memory && monitor.memory.valid {
                LabeledContent("Installed", value: MemoryFormat.string(monitor.memory.total))
                LabeledContent("Swap", value: MemoryFormat.string(monitor.memory.swap))
                LabeledContent("Compressed", value: MemoryFormat.string(monitor.memory.compressed))
            } else if !memory && monitor.disk.valid {
                LabeledContent("Capacity", value: MemoryFormat.string(monitor.disk.total))
                LabeledContent("Used", value: MemoryFormat.string(monitor.disk.used))
                LabeledContent("Purgeable", value: MemoryFormat.string(monitor.disk.purgeable))
                if let rate = monitor.trends.diskRateGBPerDay, rate > 0.1 {
                    LabeledContent("Filling at", value: MemoryFormat.perDay(gb: rate))
                }
            } else { Text("Waiting for a reading…") }
        }.font(.system(size: 11)).monospacedDigit()
    }

    private var appList: some View {
        VStack(spacing: 0) {
            Divider().padding(.horizontal, 16)
            HStack {
                Label("Apps", systemImage: "square.grid.2x2").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("With linked helpers").font(.system(size: 10)).foregroundStyle(.secondary)
                    .help("Counts the helper processes Headroom can link to an app. The rest are under System and other.")
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Refresh and sort by memory")
                    .accessibilityLabel("Refresh and sort by memory")
            }.padding(.horizontal, 18).padding(.vertical, 5)

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find an app", text: $search).textFieldStyle(.plain).font(.system(size: 12))
            }.padding(8).background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 16).padding(.bottom, 7)

            ScrollView {
                LazyVStack(spacing: 2) {
                    if monitor.loading { ProgressView().controlSize(.small).padding() }
                    else if filteredApps.isEmpty { Text(search.isEmpty ? "No apps to show" : "No matching apps").foregroundStyle(.secondary).padding() }
                    else { ForEach(filteredApps) { row in AppRow(row: row, maxBytes: maxAppBytes, monitor: monitor) } }
                    if !monitor.loading, search.isEmpty, let other = monitor.unattributed, other.processCount > 0 {
                        UnattributedRow(memory: other)
                    }
                }.padding(.horizontal, 10)
            }.frame(minHeight: min(136, PanelMetrics.size().height * 0.16), maxHeight: .infinity)

            if let message = monitor.message {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.horizontal, 18).frame(height: 48)
            }
        }
    }
    private func hideButton(_ widget: PanelWidgets.Widget) -> some View {
        Button("Hide \(widget.title)") { widgets.toggle(widget) }
    }
}

struct DisclosureChevron: View {
    let expanded: Bool
    var body: some View {
        Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
            .rotationEffect(.degrees(expanded ? 180 : 0)).foregroundStyle(.secondary)
    }
}

extension View {
    func monitorTile() -> some View {
        padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 13).fill(Color.primary.opacity(0.055)))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary.opacity(0.08)))
            .contentShape(Rectangle())
    }
}

/// Memory no app is credited with. Last in the list and without actions, so
/// the app rows keep their places.
struct UnattributedRow: View {
    let memory: UnattributedMemory
    private var amount: String {
        memory.unreadableCount == memory.processCount ? "—" : (memory.unreadableCount > 0 ? "≥ " : "") + MemoryFormat.string(memory.bytes)
    }
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "gearshape.2").font(.system(size: 15)).frame(width: 28, height: 28).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("System and other").font(.system(size: 12, weight: .medium))
                Text("\(memory.processCount) processes not linked to an app above, such as menu bar apps and web page helpers")
                    .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 2)
            Text(amount).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .help("Menu bar apps, background processes, and helpers that macOS runs outside the app they serve. Processes owned by macOS itself or other users aren't counted.")
        .accessibilityElement(children: .combine)
    }
}

struct AppRow: View {
    let row: AppMemory
    var maxBytes: UInt64
    @ObservedObject var monitor: MemoryMonitor
    @State private var hover = false
    private var protected: Bool { row.app.bundleIdentifier == "com.apple.finder" || row.app.launchDate == nil }
    var body: some View {
        HStack(spacing: 10) {
            if let icon = monitor.icon(for: row.app) {
                Image(nsImage: icon).resizable().frame(width: 28, height: 28)
            } else { Image(systemName: "app.fill").resizable().frame(width: 28, height: 28).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.app.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(row.processCount == 0 ? "Reading unavailable" : row.processCount > 1 ? "\(row.processCount) processes" : "1 process").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            Text((row.unreadableCount > 0 && row.bytes != nil ? "≥ " : "") + (row.bytes.map(MemoryFormat.string) ?? "—"))
                .font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
                .accessibilityLabel(row.bytes.map { (row.unreadableCount > 0 ? "at least " : "") + MemoryFormat.string($0) } ?? "Reading unavailable")
                .accessibilityHint(row.unreadableCount > 0 ? "Partial reading: some processes aren't readable." : "Memory footprint of the app and its linked helpers. Shared memory can overlap between apps.")
            Button(monitor.pending.contains(row.id) ? "…" : "Quit") { monitor.quit(row) }
                .buttonStyle(.bordered).controlSize(.small).disabled(protected || monitor.pending.contains(row.id))
                .help(protected ? "System app" : "Quit \(row.app.name)").accessibilityLabel("Quit \(row.app.name)")
            Menu {
                Button(FavoritesStore.shared.isPinned(row.app.bundleIdentifier ?? "") ? "Unpin from Dock" : "Pin to Dock") {
                    FavoritesStore.shared.toggle(bundleIdentifier: row.app.bundleIdentifier ?? "",
                                                 name: row.app.name, bundlePath: row.app.bundlePath)
                }
                Divider()
                Button("Force Quit…", role: .destructive) { monitor.quit(row, force: true) }
                    .disabled(protected)
            } label: { Image(systemName: "ellipsis").frame(width: 14, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("More actions for \(row.app.name)")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        // Share of the largest app's footprint: a thin meter under the name
        // column, not a row fill, so it can't read as a hover highlight.
        .background(alignment: .bottomLeading) {
            GeometryReader { geo in
                let fraction = maxBytes > 0 ? min(1, Double(row.bytes ?? 0) / Double(maxBytes)) : 0
                let track = max(0, geo.size.width - 58)
                Capsule().fill(Color(nsColor: Palette.neutralMeter).opacity(0.45))
                    .frame(width: max(2, track * fraction), height: 2)
                    .offset(x: 48, y: geo.size.height - 5)
            }.accessibilityHidden(true)
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(hover ? 0.055 : 0)))
        .trackHover($hover)
    }
}
