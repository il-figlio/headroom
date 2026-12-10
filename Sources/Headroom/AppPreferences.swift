import Foundation
import HeadroomCore
import SwiftUI

/// Opt-ins that gate work, not just visibility. Created first thing at launch
/// so the install check sees preferences as the previous launch left them.
final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()

    /// Off: nothing looks for or reads sign-ins (the monitor and Settings
    /// alike), no CLI runs, no quota request is made, and the monitor drops
    /// the cached token and deletes the cached readings.
    @Published private(set) var limitsEnabled: Bool
    /// Settled at launch; the welcome window shows at most once per install.
    let showWelcome: Bool
    var changed: (() -> Void)?

    private init() {
        // Screenshot mode never reads or writes preferences.
        if ScreenshotExport.active {
            limitsEnabled = true; showWelcome = false
            return
        }
        let defaults = UserDefaults.standard
        // The GUI gets here after the single-instance check. History commands
        // settle the same keys before opening the store in main.swift.
        let state = Onboarding.settle(defaults)
        limitsEnabled = state.limitsEnabled
        showWelcome = state.showWelcome
    }

    func setLimitsEnabled(_ enabled: Bool) {
        guard enabled != limitsEnabled else { return }
        limitsEnabled = enabled
        if !ScreenshotExport.active { UserDefaults.standard.set(enabled, forKey: Onboarding.limitsKey) }
        changed?()
    }

    func welcomePresented() {
        guard !ScreenshotExport.active else { return }
        Onboarding.welcomeShown(UserDefaults.standard)
    }

    var limitsBinding: Binding<Bool> {
        Binding(get: { self.limitsEnabled }, set: { self.setLimitsEnabled($0) })
    }
}
