import Foundation

#if os(macOS)
import Darwin
import LocalAuthentication
import Security

// Fail-closed inspection of a generic-password item's decrypt ACL before any
// secret (kSecReturnData) read is attempted. The point is that macOS has been
// observed to show the legacy "wants to use confidential information ...
// enter your keychain password" Allow/Deny sheet on some configurations even
// when a data query carries kSecUseAuthenticationUIFail (the same finding is
// documented in steipete/CodexBar, KeychainAccessPreflight.swift, MIT,
// Copyright (c) 2026 Peter Steinberger; this is an independent adaptation, not
// a copy). So instead of asking for the secret and hoping the flags suppress
// the prompt, ask for the item's attributes and reference first, read its
// decrypt ACL, and only proceed to the secret when the ACL demonstrably trusts
// this executable. Anything short of a proven "allowed" is treated as not
// authorized, which keeps a background poll from ever issuing the data query
// that could prompt.
//
// This does NOT prove macOS will never prompt: it only guarantees Headroom
// never issues a kSecReturnData query it hasn't first authorized, and the
// no-prompt behavior on a given OS build still needs a device test.

enum KeychainAccessPreflight {
    /// Whether a follow-up secret read is safe to attempt without prompting.
    enum Decision: Equatable {
        case authorized
        case notAuthorized
    }

    /// Inspect the decrypt ACL behind an item's attribute result (the
    /// `kSecValueRef` reference) and decide whether this executable is trusted.
    /// Fail closed: only a completed, positive match is `.authorized`.
    static func authorize(attributes: [String: Any], requirePartition: Bool) -> Decision {
        guard let value = attributes[kSecValueRef as String] else { return .notAuthorized }
        let item = unsafeDowncast(value as AnyObject, to: SecKeychainItem.self)
        switch evaluateDecryptACL(item: item, requirePartition: requirePartition) {
        case .allowed: return .authorized
        case .rejected, .indeterminate: return .notAuthorized
        }
    }

    // MARK: - Legacy Security SPI, resolved at runtime so a missing symbol is
    // indeterminate (fail closed) rather than a link-time failure.

    private typealias CopyItemAccess = @convention(c) (SecKeychainItem, UnsafeMutablePointer<SecAccess?>) -> OSStatus
    private typealias CopyMatchingACLs = @convention(c) (SecAccess, CFTypeRef) -> Unmanaged<CFArray>?
    private typealias CopyACLContents = @convention(c) (
        SecACL, UnsafeMutablePointer<CFArray?>, UnsafeMutablePointer<CFString?>,
        UnsafeMutablePointer<SecKeychainPromptSelector>) -> OSStatus
    private typealias CopyACLAuthorizations = @convention(c) (SecACL) -> Unmanaged<CFArray>?
    private typealias CopyACLList = @convention(c) (SecAccess, UnsafeMutablePointer<Unmanaged<CFArray>?>) -> OSStatus
    private typealias ValidateAppAtPath = @convention(c) (SecTrustedApplication, UnsafePointer<CChar>) -> OSStatus
    private typealias CopyAppRequirement = @convention(c) (
        SecTrustedApplication, UnsafeMutablePointer<Unmanaged<SecRequirement>?>) -> OSStatus

    private static let security: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/Frameworks/Security.framework/Security", RTLD_NOW)

    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        guard let security, let address = dlsym(security, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    /// The completed signature-mismatch status the legacy validator returns.
    private static let verifyFailed = OSStatus(-67576) // CSSMERR_CSP_VERIFY_FAILED

    enum ACLResult: Equatable { case allowed, rejected, indeterminate }

    static func evaluateDecryptACL(item: SecKeychainItem, requirePartition: Bool) -> ACLResult {
        guard let copyAccess = symbol("SecKeychainItemCopyAccess", as: CopyItemAccess.self),
              let copyMatchingACLs = symbol("SecAccessCopyMatchingACLList", as: CopyMatchingACLs.self),
              let copyContents = symbol("SecACLCopyContents", as: CopyACLContents.self)
        else { return .indeterminate }

        var access: SecAccess?
        guard copyAccess(item, &access) == errSecSuccess, let access else { return .indeterminate }
        guard let raw = copyMatchingACLs(access, kSecACLAuthorizationDecrypt as CFString)?.takeRetainedValue(),
              let acls = raw as? [SecACL], !acls.isEmpty
        else { return .indeterminate }

        let executablePath = executablePath()
        var sawIncomplete = false
        for acl in acls {
            var applications: CFArray?
            var description: CFString?
            var selector = SecKeychainPromptSelector()
            guard copyContents(acl, &applications, &description, &selector) == errSecSuccess else {
                sawIncomplete = true
                continue
            }
            // Any non-zero prompt selector can require authentication based on
            // the caller's signature state; a background poll can't prove that
            // safe, so treat it as rejected rather than attempt the read.
            if selector.rawValue != 0 { continue }
            let apps = applications as? [SecTrustedApplication]
            guard let apps else { sawIncomplete = true; continue }
            if apps.isEmpty { continue }
            switch validate(apps, against: executablePath) {
            case .matched:
                return requirePartition ? evaluatePartition(access: access) : .allowed
            case .rejected:
                break
            case .unknown:
                sawIncomplete = true
            }
        }
        // No ACL granted this executable. Rejected only when every ACL ran to a
        // completed mismatch; otherwise the inspection was incomplete.
        return sawIncomplete ? .indeterminate : .rejected
    }

    private enum Validation { case matched, rejected, unknown }

    private static func validate(_ apps: [SecTrustedApplication], against path: String) -> Validation {
        guard let validate = symbol("SecTrustedApplicationValidateWithPath", as: ValidateAppAtPath.self) else {
            return .unknown
        }
        var anyCompletedMismatch = false
        for app in apps {
            let status = path.withCString { validate(app, $0) }
            if status == errSecSuccess { return .matched }
            if status == verifyFailed { anyCompletedMismatch = true } else { return .unknown }
        }
        return anyCompletedMismatch ? .rejected : .unknown
    }

    // MARK: - Partition identity. Only used when requirePartition is set; an
    // ACL description with no Partitions list is treated as allowed.

    private static func evaluatePartition(access: SecAccess) -> ACLResult {
        guard let copyACLs = symbol("SecAccessCopyACLList", as: CopyACLList.self),
              let copyAuthorizations = symbol("SecACLCopyAuthorizations", as: CopyACLAuthorizations.self),
              let copyContents = symbol("SecACLCopyContents", as: CopyACLContents.self)
        else { return .indeterminate }
        var raw: Unmanaged<CFArray>?
        guard copyACLs(access, &raw) == errSecSuccess, let acls = raw?.takeRetainedValue() as? [SecACL]
        else { return .indeterminate }
        var descriptions: [String] = []
        for acl in acls {
            guard let ids = copyAuthorizations(acl)?.takeRetainedValue() as? [String],
                  ids.contains(kSecACLAuthorizationPartitionID as String)
            else { continue }
            var applications: CFArray?
            var description: CFString?
            var selector = SecKeychainPromptSelector()
            guard copyContents(acl, &applications, &description, &selector) == errSecSuccess,
                  let description
            else { return .indeterminate }
            descriptions.append(description as String)
        }
        return evaluatePartition(descriptions: descriptions, callerTeam: callerTeam())
    }

    static func evaluatePartition(descriptions: [String], callerTeam: String?) -> ACLResult {
        guard !descriptions.isEmpty else { return .allowed }
        var partitions: [String] = []
        for description in descriptions {
            guard let ids = partitionIDs(from: description) else { return .indeterminate }
            partitions += ids
        }
        guard let callerTeam, !callerTeam.isEmpty else { return .indeterminate }
        return partitions.contains("teamid:\(callerTeam)") ? .allowed : .rejected
    }

    /// The ACL description arrives as a hex-encoded binary property list whose
    /// `Partitions` key holds the partition identifiers, e.g. "teamid:ABCD1234".
    static func partitionIDs(from description: String) -> [String]? {
        let hex = Array(description.utf8)
        guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: hex.count / 2)
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let pair = String(bytes: hex[index..<index + 2], encoding: .ascii),
                  let byte = UInt8(pair, radix: 16)
            else { return nil }
            bytes.append(byte)
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        else { return nil }
        return plist["Partitions"] as? [String]
    }

    // MARK: - Self identity.

    private static func executablePath() -> String { Bundle.main.executablePath ?? CommandLine.arguments.first ?? "" }

    private static func callerTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
#endif
