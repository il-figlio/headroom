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
        var height: CGFloat = 108
        if widgets.isVisible(.favorites), !FavoritesStore.shared.items.isEmpty { height += 48 }
        if widgets.isVisible(.memory) || widgets.isVisible(.disk) { height += 150 }
        if widgets.isVisible(.agents) { height += 134 }
        if widgets.isVisible(.quota), AppPreferences.shared.limitsEnabled {
            let extraRows = AppPreferences.shared.pinnedLimits.values.reduce(0) { $0 + max(0, $1.count - 1) }
            height += 158 + CGFloat(extraRows) * 28
        }
        // Keep enough space to navigate details even with only one visible card.
        return NSSize(width: width, height: min(max(332, height), widgets.screenLimit ?? 780))
    }
}

struct PanelView: View {
    @ObservedObject var monitor: MemoryMonitor
    @ObservedObject var widgets = PanelWidgets.shared
    @ObservedObject private var preferences = AppPreferences.shared
    var close: () -> Void
    var isNotch = false
    var pin: () -> Void = {}
    enum Page: String, CaseIterable { case memory, disk, agents, limits, apps }
    @State var page: Page? = nil
    @State private var search = ""

    private var filteredApps: [AppMemory] {
        monitor.apps.filter { search.isEmpty || $0.app.name.localizedCaseInsensitiveContains(search) }
    }
    /// Largest measured footprint; scales the quiet per-row memory bars.
    private var maxAppBytes: UInt64 { monitor.apps.compactMap(\.bytes).max() ?? 0 }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                BrandIcon(size: 26).accessibilityLabel("Headroom")
                Picker("View", selection: $monitor.pane) {
                    ForEach(MemoryMonitor.Pane.allCases, id: \.self) { pane in
                        Text(pane.rawValue.capitalized).tag(pane)
                    }
                }.pickerStyle(.segmented).labelsHidden().onChange(of: monitor.pane) { _ in pin() }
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
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Close panel")
                    .accessibilityLabel("Close panel")
            }.padding(.horizontal, 16).frame(height: 54)
            switch monitor.pane {
            case .settings: SettingsView(monitor: monitor, router: monitor.settings, embedded: true)
            case .trends: HistoryView(monitor: monitor, compact: true)
            case .monitor:
                ScrollViewReader { proxy in
                    ScrollView { overview }
                        .onAppear { if let page { proxy.scrollTo(page, anchor: .top) } }
                        .onChange(of: page) { target in
                            if let target { proxy.scrollTo(target, anchor: .top) }
                        }
                }
            }
        }
        .frame(width: PanelMetrics.width, height: PanelMetrics.size().height, alignment: .top)
        .id(preferences.colorBlindColors)
        .background(isNotch ? Color(white: 0.055) : Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(isNotch ? .dark : nil)
        .onDisappear { page = nil; search = "" }
        .onChange(of: widgets.visible) { _ in page = nil }
        .onChange(of: preferences.limitsEnabled) { _ in page = nil }
        .onExitCommand(perform: close)
    }

    private func show(_ target: Page) { pin(); page = page == target ? nil : target }

    private func settings(_ tab: SettingsTab) {
        monitor.settings.tab = tab
        monitor.pane = .settings
    }

    private func disclosure(_ target: Page, title: String, symbol: String) -> some View {
        Button { show(target) } label: {
            HStack {
                Label(title, systemImage: symbol).fontWeight(.semibold)
                Spacer()
                Image(systemName: "chevron.up").foregroundStyle(.secondary)
            }.font(.system(size: 12)).frame(height: 28).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Collapse \(title)")
    }

    private var overview: some View {
        VStack(spacing: 9) {
            if widgets.isVisible(.favorites) { FavoritesDock().contextMenu { hideButton(.favorites) } }
            HStack(spacing: 8) {
                if widgets.isVisible(.memory) { metric(.memory).contextMenu { hideButton(.memory) } }
                if widgets.isVisible(.disk) { metric(.disk).contextMenu { hideButton(.disk) } }
            }.id(page == .disk ? Page.disk : Page.memory)
            if page == .memory || page == .disk {
                resourceDetails(memory: page == .memory)
            }
            if widgets.isVisible(.agents) {
                VStack(spacing: 4) {
                    if page == .agents {
                        disclosure(.agents, title: "Agents", symbol: "terminal")
                        AgentsCard(monitor: monitor, isNotch: isNotch)
                    } else {
                        Button { show(.agents) } label: {
                            AgentsCard(monitor: monitor, isNotch: isNotch, compact: true)
                        }.buttonStyle(.plain)
                    }
                }.id(Page.agents).contextMenu { hideButton(.agents) }
            }
            if widgets.isVisible(.quota), preferences.limitsEnabled {
                VStack(spacing: 4) {
                    if page == .limits {
                        disclosure(.limits, title: "Limits", symbol: "gauge")
                        limitsDetails
                    } else {
                        Button { show(.limits) } label: {
                            QuotaSummary(monitor: monitor).monitorTile()
                        }.buttonStyle(.plain)
                    }
                }.id(Page.limits).contextMenu { hideButton(.quota) }
            }
            Button { show(.apps) } label: {
                HStack {
                    Label("Apps", systemImage: "square.grid.2x2")
                    Spacer()
                    if let largest = monitor.apps.max(by: { ($0.bytes ?? 0) < ($1.bytes ?? 0) }), let bytes = largest.bytes {
                        Text("\(largest.app.name) · \(MemoryFormat.string(bytes))").foregroundStyle(.secondary).lineLimit(1)
                    }
                    Image(systemName: page == .apps ? "chevron.up" : "chevron.down").foregroundStyle(.secondary)
                }.font(.system(size: 12)).padding(.horizontal, 4).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).id(Page.apps)
            if page == .apps { appList }
        }.padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func metric(_ target: Page) -> some View {
        let memory = target == .memory
        let valid = memory ? monitor.memory.valid : monitor.disk.valid
        let status = memory ? monitor.memory.pressure.title : monitor.disk.urgency.title
        let color = memory ? monitor.memory.pressure.color : monitor.disk.urgency.color
        return Button { show(target) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(memory ? "Memory" : "Disk free", systemImage: memory ? "memorychip" : "internaldrive")
                    Spacer()
                    Image(systemName: page == target ? "chevron.up" : "chevron.down").foregroundStyle(.secondary)
                }.font(.system(size: 12, weight: .medium))
                Text(valid ? MemoryFormat.compact(memory ? monitor.memory.used : monitor.disk.free) : "—")
                    .font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
                graph(memory).frame(height: 32)
                HStack(spacing: 5) {
                    Circle().frame(width: 6, height: 6)
                    Text(valid ? status : "Unavailable")
                }.font(.system(size: 11)).foregroundStyle(Color(nsColor: valid ? color : .secondaryLabelColor))
            }.monitorTile()
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func graph(_ memory: Bool) -> some View {
        let values = memory ? monitor.trends.points.map(\.usedGB) : monitor.trends.diskPoints.map(\.freeGB)
        if values.count > 1 {
            Sparkline(values: values, color: .primary.opacity(0.84)).accessibilityHidden(true)
        } else {
            Text(monitor.historyEnabled ? "Collecting history…" : "History paused").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var limitsDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            if monitor.quotas.isEmpty {
                Text("No plan readings yet. Check your sign-ins in Settings.")
            } else {
                QuotaCard(monitor: monitor, isNotch: isNotch).environment(\.quotaExpandedByDefault, true)
            }
            HStack {
                Button("Limits settings") { settings(.limits) }
                Spacer()
                if monitor.refreshingLimits { ProgressView().controlSize(.small) }
                Button("Refresh") { monitor.refreshLimits() }.disabled(monitor.refreshingLimits)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 16)
    }

    private func resourceDetails(memory: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if memory ? monitor.memory.valid : monitor.disk.valid {
                Text(memory ? "\(monitor.memory.pressure.title) pressure · \(MemoryFormat.compact(monitor.memory.total)) installed" : "\(MemoryFormat.compact(monitor.disk.used)) used of \(MemoryFormat.compact(monitor.disk.total))")
                    .foregroundStyle(.secondary)
            } else { Text("Reading unavailable") }
            Divider()
            if memory {
                if monitor.memory.valid {
                    LabeledContent("Swap", value: MemoryFormat.string(monitor.memory.swap))
                    LabeledContent("Compressed", value: MemoryFormat.string(monitor.memory.compressed))
                }
                Text("Largest apps").font(.headline)
                ForEach(monitor.apps.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }.prefix(3)) { app in
                    LabeledContent(app.app.name, value: app.bytes.map(MemoryFormat.string) ?? "—")
                }
                Button("View all apps") { show(.apps) }
            } else if monitor.disk.valid {
                LabeledContent("Purgeable", value: MemoryFormat.string(monitor.disk.purgeable))
                if let rate = monitor.trends.diskRateGBPerDay, rate > 0.1 {
                    LabeledContent("Filling at", value: MemoryFormat.perDay(gb: rate))
                }
                Text("macOS can reclaim purgeable space when needed.").font(.caption).foregroundStyle(.secondary)
            }
        }.monitorTile()
    }

    private var appList: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Text("Helpers included").font(.system(size: 10)).foregroundStyle(.secondary)
                Button { monitor.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Refresh and sort by memory")
                    .accessibilityLabel("Refresh and sort by memory")
            }.padding(.horizontal, 8).padding(.bottom, 4)

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find an app", text: $search).textFieldStyle(.plain).font(.system(size: 12))
            }.padding(8).background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 16).padding(.bottom, 7)

            LazyVStack(spacing: 2) {
                if monitor.loading { ProgressView().controlSize(.small).frame(height: 150) }
                else if filteredApps.isEmpty { Text(search.isEmpty ? "No apps to show" : "No matching apps").foregroundStyle(.secondary).frame(height: 150) }
                else { ForEach(filteredApps) { row in AppRow(row: row, maxBytes: maxAppBytes, monitor: monitor) } }
            }

            if let message = monitor.message {
                Text(message).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3)
                    .padding(.horizontal, 18).frame(height: 48)
            }
            Divider().padding(.horizontal, 16)
            HStack {
                Text("Quit lets apps ask to save.").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button("Trends & advice") { monitor.pane = .trends }.buttonStyle(.plain).font(.system(size: 10))
            }.padding(.horizontal, 20).padding(.vertical, 13)
        }
    }
    private func hideButton(_ widget: PanelWidgets.Widget) -> some View {
        Button("Hide \(widget.title)") { widgets.toggle(widget) }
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
                .accessibilityHint(row.unreadableCount > 0 ? "Partial reading: some processes aren't readable." : "App and helper memory footprint. Shared memory can overlap between apps.")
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
