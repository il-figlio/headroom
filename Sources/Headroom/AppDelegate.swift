import AppKit
import SwiftUI
import HeadroomCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var monitor: MemoryMonitor!
    private var status: NSStatusItem!
    private let popover = NSPopover()
    private var notch: NotchController?
    private var fallback: NotchPanel?
    private var historyWindow: NSWindow?
    private let windows = UtilityWindows()
    private let settingsRouter = SettingsRouter()
    private var eventMonitors: [Any] = []
    /// This launch couldn't finish moving history out of the legacy folder.
    private let historyMoveBlocked: Bool

    init(historyMoveBlocked: Bool) {
        self.historyMoveBlocked = historyMoveBlocked
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One instance only, including launching a copied build.
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
            NSApp.terminate(nil); return
        }
        NSApp.setActivationPolicy(.accessory)
        if !ScreenshotExport.active { MoveToApplications.offerIfNeeded() }
        // Settles first-launch state before anything this launch writes preferences.
        let preferences = AppPreferences.shared
        monitor = MemoryMonitor(historyMoveBlocked: historyMoveBlocked)
        if let icon = AppBrand.icon { NSApp.applicationIconImage = icon }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.target = self; status.button?.action = #selector(togglePanel)
        status.button?.image = StatusIndicator.image()
        status.button?.imagePosition = .imageLeading
        popover.behavior = .applicationDefined; popover.animates = false; popover.delegate = self
        popover.contentSize = PanelMetrics.size()
        PanelWidgets.shared.changed = { [weak self] in self?.resizePanels(); self?.monitor.widgetsChanged() }
        preferences.changed = { [weak self] in self?.resizePanels(); self?.monitor.limitsChanged() }
        preferences.pinsChanged = { [weak self] in self?.resizePanels() }
        preferences.colorsChanged = { [weak self] in self?.updateIndicator() }
        preferences.claudeCodeReadingForgotten = { [weak self] in self?.monitor.dropClaudeCodeReading() }
        popover.contentViewController = NSHostingController(rootView: PanelView(monitor: monitor, close: { [weak self] in self?.closePanel() }))
        monitor.changed = { [weak self] in self?.updateIndicator() }
        monitor.placementChanged = { [weak self] in self?.place() }
        monitor.openActivityMonitor = {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        }
        monitor.checkForUpdates = { [weak self] in
            self?.closePanel()
            self?.monitor.updater.check()
        }
        monitor.showHistory = { [weak self] in self?.showHistory() }
        monitor.showSettings = { [weak self] tab in self?.showSettings(tab) }
        monitor.showAbout = { [weak self] in self?.showAbout() }
        installMainMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(place), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self, !self.monitor.alertVisible, !self.monitor.menuTracking else { return }
            if self.notch?.contains(NSEvent.mouseLocation) != true { self.closePanel() }
        }) { eventMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            guard let self, !self.monitor.alertVisible, !self.monitor.menuTracking else { return event }
            // Esc in Settings, Welcome, About or Trends closes that window instead.
            if event.type == .keyDown && event.keyCode == 53 && !(event.window is UtilityWindow) { self.closePanel(); return nil }
            if event.type != .keyDown, event.window !== self.popover.contentViewController?.view.window,
               event.window !== self.fallback,
               self.notch?.contains(NSEvent.mouseLocation) != true,
               event.window !== self.status.button?.window { self.closePanel() }
            return event
        }) { eventMonitors.append(local) }
        place(); updateIndicator()
        monitor.updater.start()
        if preferences.showWelcome {
            preferences.welcomePresented()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showWelcome() }
        }
        if CommandLine.arguments.contains("--show-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.togglePanel() }
        }
        if CommandLine.arguments.contains("--show-trends") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showHistory() }
        }
    }
    @objc private func place() {
        closePanel(); notch?.dispose(); notch = nil
        let dock = monitor.placement == .dock
        NSApp.setActivationPolicy(dock ? .regular : .accessory)
        if dock { status.isVisible = false; return }
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil }
        if monitor.placement.usesNotch(available: screen != nil), let screen {
            notch = NotchController(screen: screen, monitor: monitor)
            status.isVisible = false
        } else { status.isVisible = true }
    }
    private func updateIndicator() {
        status.button?.attributedTitle = StatusIndicator.title(for: monitor)
        status.button?.toolTip = "Headroom · \(monitor.memory.pressure.title) pressure · \(MemoryFormat.string(monitor.memory.swap)) swap · \(MemoryFormat.string(monitor.disk.free)) disk free"
        status.button?.setAccessibilityLabel("Headroom, \(monitor.memory.pressure.title) memory pressure")
    }
    @objc private func togglePanel() {
        if let notch { notch.openPinned(); return }
        if popover.isShown || fallback?.isVisible == true { closePanel(); return }
        // No display attached (a headless Mac reopened with `open -a` or by
        // a login item): there is nowhere to show the panel.
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        monitor.setDetailed(true)
        if monitor.placement != .dock, let button = status.button, let window = button.window, window.isVisible,
           NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) {
            PanelMetrics.setScreen(window.screen ?? NSScreen.main)
            popover.contentSize = PanelMetrics.size()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        } else {
            // macOS can hide menu extras when the menu bar runs out of room.
            // Opening the app from Finder must still give access to its controls.
            PanelMetrics.setScreen(screen)
            let frame = panelFrame(on: screen)
            let panel = NotchPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = true
            panel.level = .popUpMenu; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
            panel.contentView = NSHostingView(rootView: PanelView(monitor: monitor, close: { [weak self] in self?.closePanel() }).clipShape(RoundedRectangle(cornerRadius: 16)))
            fallback = panel
            panel.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    private func panelFrame(on screen: NSScreen) -> NSRect {
        let size = PanelMetrics.size(), bounds = screen.visibleFrame
        let dock = monitor.placement == .dock
        return NSRect(x: dock ? bounds.midX - size.width / 2 : bounds.maxX - size.width - 16,
                      y: dock ? bounds.minY + 12 : bounds.maxY - size.height - 12,
                      width: size.width, height: size.height)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard monitor != nil else { return true }
        if monitor.placement == .dock {
            if let fallback { fallback.makeKeyAndOrderFront(nil) } else { togglePanel() }
        } else if !flag { togglePanel() }
        return true
    }
    private func showHistory() {
        closePanel()
        if historyWindow == nil {
            let window = UtilityWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Headroom · Trends"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: HistoryView(monitor: monitor))
            window.center()
            historyWindow = window
        }
        historyWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func showSettings(_ tab: SettingsTab? = nil) {
        closePanel()
        if let tab { settingsRouter.tab = tab }
        windows.show(.settings, title: "Headroom Settings") {
            SettingsView(monitor: monitor, router: settingsRouter, showAbout: { [weak self] in self?.showAbout() })
        }
    }
    func showAbout() {
        closePanel()
        windows.show(.about, title: "About Headroom") { AboutView() }
    }
    private func showWelcome() {
        closePanel()
        let notch = NSScreen.screens.contains { $0.safeAreaInsets.top > 0 && $0.auxiliaryTopLeftArea != nil }
        windows.show(.welcome, title: "Welcome to Headroom") {
            WelcomeView(monitor: monitor, updater: monitor.updater, notch: notch, done: { [weak self] in self?.windows.close(.welcome) })
        }
    }
    @objc private func openSettingsFromMenu(_ sender: Any?) { showSettings() }
    @objc private func openAboutFromMenu(_ sender: Any?) { showAbout() }
    /// Never shown (accessory apps have no menu bar), but its key equivalents
    /// still work while Headroom is active: ⌘, ⌘Q, and editing in text fields.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu(title: "Headroom")
        appMenu.addItem(withTitle: "About Headroom", action: #selector(openAboutFromMenu(_:)), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(openSettingsFromMenu(_:)), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Headroom", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }
    private func closePanel() {
        guard monitor != nil, !monitor.alertVisible else { return }
        popover.performClose(nil); fallback?.orderOut(nil); fallback = nil; notch?.close(); monitor.setDetailed(false)
    }
    func popoverDidClose(_ notification: Notification) { monitor.setDetailed(false) }
    /// Re-fit every host when the widget set changes — the popover resizes
    /// live, the fallback re-anchors to the top-right, the notch re-renders.
    private func resizePanels() {
        if notch == nil { PanelMetrics.setScreen(fallback?.screen ?? status.button?.window?.screen ?? NSScreen.main) }
        popover.contentSize = PanelMetrics.size()
        if let fallback, let screen = fallback.screen ?? NSScreen.main ?? NSScreen.screens.first {
            fallback.setFrame(panelFrame(on: screen), display: true)
        }
        notch?.refresh()
    }
    func applicationWillTerminate(_ notification: Notification) {
        eventMonitors.forEach(NSEvent.removeMonitor)
        notch?.dispose()
        monitor?.refreshLogBeforeQuit()
    }
}

/// The menu-bar status item's title, shared with the screenshot scenes.
enum StatusIndicator {
    static func image() -> NSImage? {
        AppBrand.menuIcon() ?? NSImage(systemSymbolName: "memorychip", accessibilityDescription: "Headroom")
    }
    static func title(for monitor: MemoryMonitor) -> NSAttributedString {
        let text = NSMutableAttributedString(string: "  ● ", attributes: [.foregroundColor: monitor.memory.pressure.color, .font: NSFont.systemFont(ofSize: 10)])
        text.append(NSAttributedString(string: monitor.memory.valid ? MemoryFormat.compact(monitor.memory.used) : "—",
                                       attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)]))
        // Disk only earns menu-bar space when it's genuinely getting tight.
        if monitor.disk.valid && monitor.disk.urgency != .ample {
            text.append(NSAttributedString(string: "  ● ", attributes: [.foregroundColor: monitor.disk.urgency.color, .font: NSFont.systemFont(ofSize: 10)]))
            text.append(NSAttributedString(string: MemoryFormat.compact(monitor.disk.free),
                                           attributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)]))
        }
        return text
    }
}
