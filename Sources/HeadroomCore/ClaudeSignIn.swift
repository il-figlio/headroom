import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Quota switches the app layer owns. Core defaults to no Keychain access,
/// so nothing (tests included) reaches the login Keychain unless the app
/// turns it on: Limits on and Claude Code connected in Settings.
public enum QuotaSettings {
    /// Persisted "Claude Code connected" choice; off when unset. A new key:
    /// earlier builds' default-on "limitsUseClaudeKeychain" must not carry
    /// anyone into Keychain reads they never asked for.
    public static let claudeKeychainKey = "limitsClaudeCodeKeychainConnected"
    private static let lock = NSLock()
    private static var keychain = false

    public static var useClaudeKeychain: Bool {
        get { lock.lock(); defer { lock.unlock() }; return keychain }
        set { lock.lock(); keychain = newValue; lock.unlock() }
    }
}

/// Metadata about Claude Code's Keychain item. Never carries the secret.
public struct KeychainItemInfo: Equatable, Sendable {
    public var modified: Date?
    public init(modified: Date?) { self.modified = modified }
}

/// Outcome of a non-interactive secret read.
public enum KeychainSecret: Equatable, Sendable {
    case found(Data)
    case missing
    /// The item exists but reading it would need a prompt (or consent was refused).
    case needsPrompt
    case failed(OSStatus)
}

/// Claude Code's "Claude Code-credentials" login-Keychain item, behind a
/// protocol so tests never touch the real Keychain. Only
/// `readSecretWithConsent` may show UI.
public protocol ClaudeKeychain: Sendable {
    /// Attributes only (existence and modification date): no secret, no UI.
    func itemInfo() -> KeychainItemInfo?
    /// The secret, read with UI disabled and only after the preflight says
    /// the read can't prompt; fails instead of prompting. Background polls.
    func readSecret() -> KeychainSecret
    /// The secret, with macOS free to ask the user (its Allow / Always Allow
    /// sheet). Only the Connect button, pressed by the user, calls this.
    func readSecretWithConsent() -> KeychainSecret
}

struct SystemClaudeKeychain: ClaudeKeychain {
    static let service = "Claude Code-credentials"
    typealias CopyMatching = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias Authorize = @Sendable ([String: Any]) -> KeychainAccessPreflight.Decision
    /// Inspects a prefetched item's decrypt ACL and decides whether a secret
    /// read is authorized. Defaults to the real Security SPI; tests inject a
    /// fake so no keychain is touched. Declared before `copyMatching` so the
    /// trailing-closure call sites keep binding to `copyMatching`.
    // A Claude sign-in is read only when its ACL trusts this executable AND its
    // partition list includes this team. An unsigned build has no team, so it
    // fails closed and never issues the secret read.
    var authorize: Authorize = { KeychainAccessPreflight.authorize(attributes: $0, requirePartition: true) }
    var copyMatching: CopyMatching = { SecItemCopyMatching($0, $1) }

    /// Both no-UI switches: `LAContext.interactionNotAllowed` is the modern
    /// one, but on some configurations the legacy login Keychain's Allow/Deny
    /// sheet can still appear for a secret read even with `kSecUseAuthenticationUIFail`
    /// set, so a `kSecReturnData` query is never issued until the decrypt ACL
    /// is inspected with a `kSecReturnAttributes` + `kSecReturnRef` read.
    static func query(returning keys: [CFString], allowingUI: Bool = false) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        for key in keys { query[key as String] = true }
        if allowingUI { return query }
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        #if canImport(LocalAuthentication)
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        #endif
        return query
    }

    func itemInfo() -> KeychainItemInfo? {
        var item: CFTypeRef?
        guard copyMatching(Self.query(returning: [kSecReturnAttributes]) as CFDictionary, &item) == errSecSuccess
        else { return nil }
        let attributes = item as? [String: Any]
        return KeychainItemInfo(modified: attributes?[kSecAttrModificationDate as String] as? Date)
    }

    func readSecret() -> KeychainSecret {
        // Preflight first: attributes and reference only, never the secret.
        // Only an authorized item reaches the kSecReturnData query below, so a
        // background poll never issues the read that can show the legacy sheet.
        var ref: CFTypeRef?
        let preflight = copyMatching(Self.query(returning: [kSecReturnAttributes, kSecReturnRef]) as CFDictionary, &ref)
        switch preflight {
        case errSecSuccess: break
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem:
            return .needsPrompt
        default: return .failed(preflight)
        }
        guard authorize((ref as? [String: Any]) ?? [:]) == .authorized else { return .needsPrompt }

        return secret(Self.query(returning: [kSecReturnData]))
    }

    func readSecretWithConsent() -> KeychainSecret {
        secret(Self.query(returning: [kSecReturnData], allowingUI: true))
    }

    private func secret(_ query: [String: Any]) -> KeychainSecret {
        var item: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return .failed(status) }
            return .found(data)
        case errSecItemNotFound: return .missing
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNoAccessForItem:
            return .needsPrompt
        default: return .failed(status)
        }
    }
}

/// What a sign-in change looks like from the outside: file modification
/// times and the Keychain item's modification date. Gathered without
/// opening a file or reading a secret. A cached token is reused only while
/// this is unchanged since it was read, and a credential failure is retried
/// early once it changes.
struct SignInStamp: Equatable, Sendable {
    var claudeFile: Date?
    var anteFile: Date?
    var keychain: KeychainItemInfo?
}
