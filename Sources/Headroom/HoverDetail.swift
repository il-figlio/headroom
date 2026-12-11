import AppKit
import SwiftUI

/// Hover tracking for row highlights that works where SwiftUI's `onHover`
/// doesn't: the notch expands on hover without activating Headroom. Each
/// region owns an AppKit tracking area with `.activeAlways`, which fires in a
/// non-key, non-activating panel of an inactive app. Headroom shows no hover
/// bubbles: details live behind a click, not under the pointer.
extension View {
    func trackHover(_ hovering: Binding<Bool>) -> some View {
        background(HoverRegion(onHover: { hovering.wrappedValue = $0 }).allowedInScreenshots())
    }
}

private extension HoverRegion {
    /// Screenshot export renders with no hover sensors at all, so no row can
    /// carry hover state into a capture.
    @ViewBuilder func allowedInScreenshots() -> some View {
        if !ScreenshotExport.active { self }
    }
}

private struct HoverRegion: NSViewRepresentable {
    var onHover: ((Bool) -> Void)?

    func makeNSView(context: Context) -> HoverTrackingView { HoverTrackingView() }
    func updateNSView(_ view: HoverTrackingView, context: Context) {
        view.onHover = onHover
    }
    static func dismantleNSView(_ view: HoverTrackingView, coordinator: ()) { view.reset() }
}

final class HoverTrackingView: NSView {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?
    private(set) var inside = false

    /// Purely a sensor: clicks and scrolls go to the SwiftUI content above.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // SwiftUI's platform-view hosts don't clip, which makes `visibleRect`
        // spill past the row; clip so the sensor is exactly the row.
        if #available(macOS 14, *) { clipsToBounds = true }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Explicit rect (not `.inVisibleRect`): bounds clipped to what the
    /// enclosing scroll view shows. `.activeAlways` is the point — it fires
    /// while the notch panel isn't key and Headroom isn't the active app.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = nil
        let rect = bounds.intersection(visibleRect)
        guard !rect.isEmpty else { return }
        let tracking = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeAlways],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking); area = tracking
        scheduleSync()
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { setInside(true) }
    override func mouseExited(with event: NSEvent) { setInside(false) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { reset() } else { updateTrackingAreas() }
    }

    func reset() { if inside { setInside(false) } }

    /// A recreated tracking area doesn't report the pointer it was created
    /// under, and content that scrolls or re-lays out from under a still
    /// pointer never gets `mouseExited`. Re-check against the pointer after
    /// the layout pass (not during it: `onHover` writes SwiftUI state).
    private var syncScheduled = false
    private func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.syncScheduled = false
            self?.syncWithPointer()
        }
    }
    func syncWithPointer() {
        let pointer = NSEvent.mouseLocation
        guard let window, window.isVisible, let rect = screenRect else {
            if inside { setInside(false) }
            return
        }
        if inside {
            if !rect.insetBy(dx: -1, dy: -1).contains(pointer) { setInside(false) }
        } else if rect.contains(pointer),
                  NSWindow.windowNumber(at: pointer, belowWindowWithWindowNumber: 0) == window.windowNumber {
            setInside(true)
        }
    }

    /// Regions currently reporting the pointer inside. While any is, one
    /// shared timer and a scroll monitor keep re-checking them, so a missed
    /// exit can't leave a row highlighted (or its row buttons revealed).
    private static let insideViews = NSHashTable<HoverTrackingView>.weakObjects()
    private static var insideWatch: Timer?
    private static var scrollMonitor: Any?
    private static func watch(_ view: HoverTrackingView, _ inside: Bool) {
        if inside { insideViews.add(view) } else { insideViews.remove(view) }
        if insideViews.allObjects.isEmpty {
            stopWatching()
        } else if insideWatch == nil {
            insideWatch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in recheckInside() }
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                // After the scroll has moved the content.
                DispatchQueue.main.async { recheckInside() }
                return event
            }
        }
    }
    private static func stopWatching() {
        insideWatch?.invalidate(); insideWatch = nil
        if let monitor = scrollMonitor { NSEvent.removeMonitor(monitor) }
        scrollMonitor = nil
    }
    private static func recheckInside() {
        let views = insideViews.allObjects
        if views.isEmpty { stopWatching() }
        for view in views { view.syncWithPointer() }
    }

    /// Screen rect of the region, clipped to what's visible in its scroll view.
    var screenRect: NSRect? {
        guard let window else { return nil }
        let visible = bounds.intersection(visibleRect)
        guard !visible.isEmpty else { return nil }
        return window.convertToScreen(convert(visible, to: nil))
    }

    func setInside(_ value: Bool) {
        guard value != inside else { return }
        inside = value
        Self.watch(self, value)
        onHover?(value)
    }
}
