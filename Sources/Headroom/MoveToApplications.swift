import AppKit
import Darwin

/// Sparkle can't update a copy running from Downloads, a disk image, or the
/// read-only place macOS runs a quarantined download from. At launch,
/// Headroom offers once to move itself into /Applications and relaunch.
/// Another app already at /Applications/Headroom.app (Homebrew's official
/// `headroom` cask is a different app) is never replaced.
enum MoveToApplications {
    static let suppressKey = "moveToApplicationsDeclined"
    private static let destination = URL(fileURLWithPath: "/Applications/Headroom.app")

    /// The bundle's real location: macOS runs a quarantined download from a
    /// random read-only path, which says nothing about where the file is.
    static func originalBundleURL() -> URL {
        let running = Bundle.main.bundleURL
        guard running.path.contains("/AppTranslocation/"),
              let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
              let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL")
        else { return running }
        typealias Original = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        let original = unsafeBitCast(symbol, to: Original.self)
        return original(running as CFURL, nil)?.takeRetainedValue() as URL? ?? running
    }

    static func needsMove(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        return !(path.hasPrefix("/Applications/") || path.hasPrefix(home + "/"))
    }

    /// Main thread, once at launch.
    static func offerIfNeeded() {
        let source = originalBundleURL()
        guard needsMove(source), !UserDefaults.standard.bool(forKey: suppressKey) else { return }
        let alert = NSAlert()
        alert.messageText = "Move Headroom to your Applications folder?"
        alert.informativeText = "Headroom can only update itself from the Applications folder. It will move itself there and reopen."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: suppressKey) }
        guard answer == .alertFirstButtonReturn else { return }
        do {
            try move(from: source)
            relaunch()
        } catch {
            let failed = NSAlert()
            failed.messageText = "Headroom couldn't move itself"
            failed.informativeText = error.localizedDescription + "\n\nDrag Headroom.app into Applications in Finder, then open it from there."
            failed.runModal()
        }
    }

    struct Problem: LocalizedError { let errorDescription: String? }

    private static func move(from source: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: destination.path) {
            guard Bundle(url: destination)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                throw Problem(errorDescription: "Another app named Headroom is already in Applications, so this one wasn't moved.")
            }
            try files.trashItem(at: destination, resultingItemURL: nil)
        }
        try files.copyItem(at: source, to: destination)
        // Leave a disk image alone; anywhere else the old copy goes to the Trash.
        if !source.path.hasPrefix("/Volumes/") { try? files.trashItem(at: source, resultingItemURL: nil) }
    }

    /// Opens the moved copy once this process has exited, so the
    /// single-instance check lets it start.
    private static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "while /bin/kill -0 \(getpid()) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", destination.path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
