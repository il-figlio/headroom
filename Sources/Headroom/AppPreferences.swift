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
    @Published private(set) var pinnedLimits: [String: [String]] = [:]
    private static let pinsKey = "pinnedLimits"
    var pinsChanged: (() -> Void)?

    func pinLimits(_ labels: [String], for account: String) {
        pinnedLimits[account] = labels.isEmpty ? nil : labels
        if !ScreenshotExport.active { UserDefaults.standard.set(pinnedLimits, forKey: Self.pinsKey) }
        pinsChanged?()
    }

    /// Claude Code's Keychain sign-in was connected with Settings' Connect
    /// button; off until then. Only has an effect while Limits is on.
    @Published private(set) var claudeCodeConnected: Bool
    /// Okabe–Ito status colours; off by default.
    @Published private(set) var colorBlindColors: Bool
    /// Settled at launch; the welcome window shows at most once per install.
    let showWelcome: Bool
    var changed: (() -> Void)?
    /// Claude Code was disconnected and the Claude Code reading being shown
    /// may have been fetched with the Keychain token. Called before `changed`.
    var claudeCodeReadingForgotten: (() -> Void)?
    /// The palette switched; redraw what isn't SwiftUI (the menu bar title).
    var colorsChanged: (() -> Void)?
    static let colorBlindKey = "colorBlindColors"

    private init() {
        // Screenshot mode never reads or writes preferences, or the Keychain.
        if ScreenshotExport.active {
            limitsEnabled = true; claudeCodeConnected = false; showWelcome = false; colorBlindColors = false
            QuotaSettings.useClaudeKeychain = false
            return
        }
        let defaults = UserDefaults.standard
        // The GUI gets here after the single-instance check. History commands
        // settle the same keys before opening the store in main.swift.
        let state = Onboarding.settle(defaults)
        limitsEnabled = state.limitsEnabled
        pinnedLimits = defaults.dictionary(forKey: Self.pinsKey) as? [String: [String]] ?? [:]
        claudeCodeConnected = defaults.bool(forKey: QuotaSettings.claudeKeychainKey)
        showWelcome = state.showWelcome
        colorBlindColors = defaults.bool(forKey: Self.colorBlindKey)
        Palette.colorBlind = colorBlindColors
        syncQuotaSettings()
    }

    /// Core reaches the Keychain only while Limits is on and Claude Code is connected.
    private func syncQuotaSettings() {
        QuotaSettings.useClaudeKeychain = !ScreenshotExport.active && limitsEnabled && claudeCodeConnected
    }

    func setLimitsEnabled(_ enabled: Bool) {
        guard enabled != limitsEnabled else { return }
        limitsEnabled = enabled
        if !enabled {
            pinnedLimits = [:]
            if !ScreenshotExport.active { UserDefaults.standard.removeObject(forKey: Self.pinsKey) }
        }
        if !ScreenshotExport.active { UserDefaults.standard.set(enabled, forKey: Onboarding.limitsKey) }
        syncQuotaSettings()
        changed?()
    }

    /// Settings' Connect button. Turns Keychain use on, then reads Claude
    /// Code's item once with macOS free to ask (its Allow / Always Allow
    /// sheet). Anything short of a usable token turns it back off. Returns
    /// the line Settings shows, or nil once connected.
    @MainActor func connectClaudeCode() async -> String? {
        guard !ScreenshotExport.active, limitsEnabled, !claudeCodeConnected else { return nil }
        claudeCodeConnected = true
        syncQuotaSettings()
        // Off main: macOS holds the read while its sheet is up.
        let outcome = await Task.detached(priority: .userInitiated) { QuotaSources.connectClaudeKeychain() }.value
        // Limits, or the connection itself, may have been turned off meanwhile.
        guard claudeCodeConnected else { return nil }
        guard outcome == .connected, limitsEnabled else {
            disconnectClaudeCode()
            guard limitsEnabled else { return nil }
            switch outcome {
            case .connected: return nil
            case .notSignedIn: return "Claude Code isn't signed in on this Mac. Run `claude` in Terminal to sign in, then press Connect again."
            case .declined: return "Headroom didn't get access, so nothing was read. Press Connect again and choose Allow or Always Allow."
            case .failed(let message): return message
            }
        }
        UserDefaults.standard.set(true, forKey: QuotaSettings.claudeKeychainKey)
        changed?()
        return nil
    }

    func disconnectClaudeCode() {
        guard claudeCodeConnected else { return }
        claudeCodeConnected = false
        if !ScreenshotExport.active { UserDefaults.standard.set(false, forKey: QuotaSettings.claudeKeychainKey) }
        syncQuotaSettings()
        // After the sync, so no new read can reach the Keychain: a token
        // already read from it goes now, not at a fetch that may never come.
        // The reading it may have fetched leaves the card and the cache too.
        if QuotaSources.forgetKeychainSignIn() { claudeCodeReadingForgotten?() }
        changed?()
    }

    func setColorBlindColors(_ enabled: Bool) {
        guard enabled != colorBlindColors else { return }
        Palette.colorBlind = enabled
        colorBlindColors = enabled
        if !ScreenshotExport.active { UserDefaults.standard.set(enabled, forKey: Self.colorBlindKey) }
        colorsChanged?()
    }

    func welcomePresented() {
        guard !ScreenshotExport.active else { return }
        Onboarding.welcomeShown(UserDefaults.standard)
    }

    var limitsBinding: Binding<Bool> {
        Binding(get: { self.limitsEnabled }, set: { self.setLimitsEnabled($0) })
    }

    var colorBlindBinding: Binding<Bool> {
        Binding(get: { self.colorBlindColors }, set: { self.setColorBlindColors($0) })
    }
}
