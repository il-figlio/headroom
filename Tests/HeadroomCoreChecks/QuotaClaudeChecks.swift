import Foundation
import Testing
#if canImport(Security)
import Security
#endif
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
@testable import HeadroomCore

// Claude Code sign-in checks. Every Keychain, HTTP and `claude --version`
// call goes to a fake: the real login Keychain, the network, the real CLI
// and the real ~/.claude are never touched.

private final class FakeKeychain: ClaudeKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var _info: KeychainItemInfo?
    private var _secret: KeychainSecret
    private var _calls = 0
    private var _secretReads = 0
    private var _consentReads = 0
    /// What the consent read returns (the user's answer to macOS's sheet).
    private let consent: KeychainSecret

    init(info: KeychainItemInfo? = nil, secret: KeychainSecret = .missing, consent: KeychainSecret = .missing) {
        _info = info; _secret = secret; self.consent = consent
    }
    var consentReads: Int { lock.lock(); defer { lock.unlock() }; return _consentReads }
    func readSecretWithConsent() -> KeychainSecret {
        lock.lock(); defer { lock.unlock() }
        _calls += 1
        _consentReads += 1
        return consent
    }
    var info: KeychainItemInfo? {
        get { lock.lock(); defer { lock.unlock() }; return _info }
        set { lock.lock(); _info = newValue; lock.unlock() }
    }
    var secret: KeychainSecret {
        get { lock.lock(); defer { lock.unlock() }; return _secret }
        set { lock.lock(); _secret = newValue; lock.unlock() }
    }
    /// Attribute and secret reads together.
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    var secretReads: Int { lock.lock(); defer { lock.unlock() }; return _secretReads }

    func itemInfo() -> KeychainItemInfo? {
        lock.lock(); defer { lock.unlock() }
        _calls += 1
        return _info
    }
    func readSecret() -> KeychainSecret {
        lock.lock(); defer { lock.unlock() }
        _calls += 1
        _secretReads += 1
        return _secret
    }
}

/// A switch a check can flip between fetches.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _on: Bool
    init(_ on: Bool) { _on = on }
    var on: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _on }
        set { lock.lock(); _on = newValue; lock.unlock() }
    }
}

private final class FakeHTTP: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [(URL, [String: String])] = []
    private let respond: @Sendable (URL) -> (Int, String)

    init(respond: @escaping @Sendable (URL) -> (Int, String) = { _ in (200, #"{"five_hour":{"utilization":10}}"#) }) {
        self.respond = respond
    }
    var requests: [(URL, [String: String])] { lock.lock(); defer { lock.unlock() }; return _requests }

    private func record(_ url: URL, _ headers: [String: String]) {
        lock.lock(); _requests.append((url, headers)); lock.unlock()
    }

    var get: QuotaHTTP.Get {
        { url, headers in
            self.record(url, headers)
            let (status, body) = self.respond(url)
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

private struct Home {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-check-\(UUID().uuidString)")

    func write(_ relative: String, _ contents: String, executable: Bool = false, modified: Date? = nil) {
        let file = url.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? contents.write(to: file, atomically: true, encoding: .utf8)
        var attributes: [FileAttributeKey: Any] = [:]
        if executable { attributes[.posixPermissions] = 0o700 }
        if let modified { attributes[.modificationDate] = modified }
        if !attributes.isEmpty { try? FileManager.default.setAttributes(attributes, ofItemAtPath: file.path) }
    }
    func delete(_ relative: String) { try? FileManager.default.removeItem(at: url.appendingPathComponent(relative)) }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

private let expiredFile = #"{"claudeAiOauth":{"accessToken":"file-old","expiresAt":1000}}"#
private let validFile = #"{"claudeAiOauth":{"accessToken":"file-new","expiresAt":4102444800000,"subscriptionType":"max"}}"#
private let keychainRecord = Data(#"{"claudeAiOauth":{"accessToken":"kc-token","expiresAt":4102444800000,"subscriptionType":"pro"}}"#.utf8)

private func source(_ keychain: FakeKeychain, allowed: Bool = true, http: FakeHTTP = FakeHTTP()) -> ClaudeQuotaSource {
    ClaudeQuotaSource(keychain: keychain, keychainAllowed: { allowed }, http: http.get)
}

// MARK: - Participation and detection

@Test func keychainOnlyUserGetsAClaudeSource() {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: Date(timeIntervalSince1970: 1)))
    let claude = source(keychain)
    let selection = QuotaSources.select(home: home.url, from: [claude], ante: [])
    #expect(selection.sources.count == 1 && selection.sources.first is ClaudeQuotaSource)
    #expect(!selection.claudeCodeHidden)
    let detected = QuotaSources.detect(home: home.url, from: [claude], ante: [])
    #expect(detected == .init(names: ["Claude (Claude Code — Keychain)"], claudeCodeHidden: false))
}

@Test func detectionNamesFileKeychainAndAnteFile() {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, expiredFile)
    home.write(ClaudeQuotaSource.anteFile, "{}")
    let claude = source(FakeKeychain(info: .init(modified: nil)))
    #expect(QuotaSources.detect(home: home.url, from: [claude], ante: []).names
        == ["Claude (Claude Code — file, Keychain)", "Claude (Ante)"])
}

@Test func keychainSettingOffMakesNoKeychainCalls() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: Date()), secret: .found(keychainRecord))
    let http = FakeHTTP()
    let claude = source(keychain, allowed: false, http: http)
    #expect(QuotaSources.select(home: home.url, from: [claude], ante: []).sources.isEmpty)
    #expect(QuotaSources.detect(home: home.url, from: [claude], ante: []).names.isEmpty)

    home.write(ClaudeQuotaSource.claudeFile, expiredFile)
    let reading = await claude.fetch(home: home.url)
    #expect(reading.error == "Claude sign-in expired — run `claude` to sign in again.")
    #expect(!claude.noteSignInChange(home: home.url))
    #expect(keychain.calls == 0)
    #expect(http.requests.isEmpty)
}

@Test func namedAnteAccountsSuppressClaudeCodeWithoutTouchingKeychain() {
    let home = Home(); defer { home.remove() }
    home.write(AnteClaudeQuotaSource.executablePath, "#!/bin/sh\nexit 1\n", executable: true)
    home.write(AnteClaudeQuotaSource.directory + "/personal.json", "{}")
    home.write(ClaudeQuotaSource.claudeFile, validFile)
    let keychain = FakeKeychain(info: .init(modified: Date()))
    let claude = source(keychain)
    let selection = QuotaSources.select(home: home.url, from: [claude])
    #expect(selection.claudeCodeHidden)
    #expect(!selection.sources.contains { $0 is ClaudeQuotaSource })
    #expect(selection.sources.compactMap { ($0 as? AnteClaudeQuotaSource)?.account } == ["personal"])
    let detected = QuotaSources.detect(home: home.url, from: [claude])
    #expect(detected == .init(names: ["Claude (Ante: personal)"], claudeCodeHidden: true))
    #expect(keychain.calls == 0)
}

// MARK: - Credential order and copy

@Test func expiredFileFallsBackToKeychain() async throws {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, expiredFile)
    let keychain = FakeKeychain(info: .init(modified: Date()), secret: .found(keychainRecord))
    let creds = try ClaudeQuotaSource.readCredentials(home: home.url, keychain: keychain)
    #expect(creds.accessToken == "kc-token" && creds.origin == .keychain)

    let http = FakeHTTP()
    let reading = await source(keychain, http: http).fetch(home: home.url)
    #expect(reading.error == nil && reading.plan == "Pro")
    #expect(http.requests.first?.1["Authorization"] == "Bearer kc-token")
}

@Test func validFileWinsWithoutReadingKeychain() throws {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, validFile)
    let keychain = FakeKeychain(info: .init(modified: Date()), secret: .found(keychainRecord))
    let creds = try ClaudeQuotaSource.readCredentials(home: home.url, keychain: keychain)
    #expect(creds.accessToken == "file-new" && creds.origin == .claudeFile)
    #expect(keychain.calls == 0)
}

@Test func errorCopyNamesTheRightFix() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.anteFile, #"{"access_token":"a","expires_at":"2000-01-01T00:00:00Z"}"#)
    #expect(await source(FakeKeychain()).fetch(home: home.url).error
        == "Claude sign-in expired — run `ante` to sign in again.")

    let prompt = await source(FakeKeychain(info: .init(modified: nil), secret: .needsPrompt)).fetch(home: home.url)
    #expect(prompt.error
        == "Claude Code's Keychain sign-in needs your OK again. Press Connect in Settings → Limits.")

    let expiredKeychain = Data(#"{"claudeAiOauth":{"accessToken":"k","expiresAt":1000}}"#.utf8)
    let stale = await source(FakeKeychain(info: .init(modified: nil), secret: .found(expiredKeychain))).fetch(home: home.url)
    #expect(stale.error == "Claude sign-in expired — run `claude` to sign in again.")

    let empty = Home(); defer { empty.remove() }
    #expect(await source(FakeKeychain()).fetch(home: empty.url).error == "No Claude sign-in found — run `claude` to sign in.")
}

@Test func http401NamesTheSignInsOwnCommand() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.anteFile, #"{"access_token":"a","expires_at":"2099-01-01T00:00:00Z"}"#)
    let reading = await source(FakeKeychain(), http: FakeHTTP { _ in (401, "{}") }).fetch(home: home.url)
    #expect(reading.error == "Claude sign-in expired — run `ante` to sign in again.")
}

// MARK: - Freshness

@Test func fileChangeAfterFailureRetriesAndSaysRefreshing() async {
    let home = Home(); defer { home.remove() }
    let then = Date(timeIntervalSince1970: 1_700_000_000)
    home.write(ClaudeQuotaSource.claudeFile, expiredFile, modified: then)
    let http = FakeHTTP()
    let claude = source(FakeKeychain(), allowed: false, http: http)

    let failed = await claude.fetch(home: home.url)
    #expect(failed.error == "Claude sign-in expired — run `claude` to sign in again.")
    #expect(!claude.noteSignInChange(home: home.url), "nothing changed yet")
    // Still gated: a second fetch replays the cause without a request.
    #expect(await claude.fetch(home: home.url).error?.hasPrefix("Claude sign-in expired") == true)
    #expect(http.requests.isEmpty)

    home.write(ClaudeQuotaSource.claudeFile, validFile, modified: then.addingTimeInterval(60))
    #expect(claude.noteSignInChange(home: home.url))
    #expect(!claude.noteSignInChange(home: home.url), "reported once per change")
    let marked = QuotaSources.markClaudeSignInChanged([failed])
    #expect(marked.first?.error == "Claude Code sign-in changed — refreshing")

    let retried = await claude.fetch(home: home.url)
    #expect(retried.error == nil && retried.windows.map(\.label) == ["5h"])
    #expect(http.requests.count == 1)
}

@Test func keychainChangeAfterFailureIsNoticedWithoutReadingTheSecret() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: Date(timeIntervalSince1970: 1)), secret: .needsPrompt)
    let claude = source(keychain)
    #expect(await claude.fetch(home: home.url).error == ClaudeQuotaSource.keychainPromptMessage)
    #expect(!claude.noteSignInChange(home: home.url))
    keychain.info = .init(modified: Date(timeIntervalSince1970: 2))
    #expect(claude.noteSignInChange(home: home.url))
}

@Test func markingOnlyTouchesTheFailedClaudeCodeReading() {
    var claudeCode = QuotaReading(provider: .claude); claudeCode.error = "old"
    var ante = QuotaReading(provider: .claude); ante.account = "work"; ante.error = "old"
    let healthy = QuotaReading(provider: .codex)
    let marked = QuotaSources.markClaudeSignInChanged([claudeCode, ante, healthy])
    #expect(marked.map(\.error) == [ClaudeQuotaSource.signInChangedMessage, "old", nil])
}

// MARK: - A cached token never outlives the sign-in it came from

private let accountA = #"{"claudeAiOauth":{"accessToken":"token-a","expiresAt":4102444800000,"subscriptionType":"max"}}"#
private let accountB = #"{"claudeAiOauth":{"accessToken":"token-b","expiresAt":4102444800000,"subscriptionType":"pro"}}"#
private let signedInAt = Date(timeIntervalSince1970: 1_700_000_000)

@Test func accountSwitchIsUsedByTheNextFetch() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, accountA, modified: signedInAt)
    let http = FakeHTTP()
    let claude = source(FakeKeychain(), allowed: false, http: http)
    #expect(await claude.fetch(home: home.url).plan == "Max")
    #expect(await claude.fetch(home: home.url).plan == "Max")

    // `claude` signed in as someone else: nothing failed, the old token
    // hasn't expired, and the file's modification date is all that changed.
    home.write(ClaudeQuotaSource.claudeFile, accountB, modified: signedInAt.addingTimeInterval(60))
    #expect(!claude.noteSignInChange(home: home.url), "no failure, so the minute check stays free")
    let switched = await claude.fetch(home: home.url)
    #expect(switched.error == nil && switched.plan == "Pro")
    #expect(http.requests.map { $0.1["Authorization"] } == ["Bearer token-a", "Bearer token-a", "Bearer token-b"])
}

@Test func deletedSignInIsNeitherSentNorReplayed() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, accountA, modified: signedInAt)
    let http = FakeHTTP()
    let claude = source(FakeKeychain(), allowed: false, http: http)
    #expect(await claude.fetch(home: home.url).windows.map(\.label) == ["5h"])

    home.delete(ClaudeQuotaSource.claudeFile)
    let gone = await claude.fetch(home: home.url)
    #expect(gone.error == "No Claude sign-in found — run `claude` to sign in.")
    #expect(gone.plan == nil && gone.windows.isEmpty, "the removed account's readings aren't replayed")
    #expect(http.requests.count == 1, "the removed account's token isn't sent again")
}

@Test func credentialWithoutExpiryFollowsTheSignInToo() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, #"{"claudeAiOauth":{"accessToken":"forever-a"}}"#, modified: signedInAt)
    let http = FakeHTTP()
    let claude = source(FakeKeychain(), allowed: false, http: http)
    _ = await claude.fetch(home: home.url)
    home.write(ClaudeQuotaSource.claudeFile, #"{"claudeAiOauth":{"accessToken":"forever-b"}}"#,
               modified: signedInAt.addingTimeInterval(60))
    _ = await claude.fetch(home: home.url)
    home.delete(ClaudeQuotaSource.claudeFile)
    #expect(await claude.fetch(home: home.url).error == "No Claude sign-in found — run `claude` to sign in.")
    #expect(http.requests.map { $0.1["Authorization"] } == ["Bearer forever-a", "Bearer forever-b"])
}

// Connect is the only consent read. Its token serves later polls without a
// second Keychain read of either kind, even though the no-prompt read would
// refuse (macOS hasn't added Headroom to the item's access list).
@Test func connectReadsOnceWithConsentThenPollsUseTheToken() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .needsPrompt, consent: .found(keychainRecord))
    let http = FakeHTTP()
    let claude = source(keychain, http: http)
    #expect(claude.connectKeychain(home: home.url) == .connected)
    let reading = await claude.fetch(home: home.url)
    #expect(reading.error == nil && reading.plan == "Pro")
    _ = await claude.fetch(home: home.url)
    #expect(keychain.consentReads == 1 && keychain.secretReads == 0)
    #expect(http.requests.map { $0.1["Authorization"] } == ["Bearer kc-token", "Bearer kc-token"])

    // Claude Code renewed its sign-in: the background read can't get the
    // new one without a prompt, so it asks for Connect instead of prompting.
    keychain.info = .init(modified: signedInAt.addingTimeInterval(60))
    let renewed = await claude.fetch(home: home.url)
    #expect(renewed.error == ClaudeQuotaSource.keychainPromptMessage)
    #expect(keychain.consentReads == 1 && keychain.secretReads == 1)
}

@Test func connectReportsDenyAndSignedOutWithoutCaching() async {
    let home = Home(); defer { home.remove() }
    let denied = FakeKeychain(info: .init(modified: signedInAt), secret: .needsPrompt, consent: .needsPrompt)
    #expect(source(denied).connectKeychain(home: home.url) == .declined)
    #expect(source(FakeKeychain(consent: .missing)).connectKeychain(home: home.url) == .notSignedIn)
    let expired = FakeKeychain(consent: .found(Data(#"{"claudeAiOauth":{"accessToken":"old","expiresAt":1000}}"#.utf8)))
    #expect(source(expired).connectKeychain(home: home.url) == .failed(ClaudeQuotaSource.expiredMessage(.keychain)))
    // A refused Connect leaves nothing for a poll to use.
    let http = FakeHTTP()
    let claude = source(denied, http: http)
    _ = claude.connectKeychain(home: home.url)
    #expect(await claude.fetch(home: home.url).error == ClaudeQuotaSource.keychainPromptMessage)
    #expect(http.requests.isEmpty)
}

@Test func onlyTheConsentQueryMayShowUI() {
    let queries = QueryLog()
    let keychain = SystemClaudeKeychain(authorize: { _ in .authorized }, copyMatching: { query, result in
        queries.add(query as NSDictionary)
        result?.pointee = Data("token".utf8) as CFData
        return errSecSuccess
    })
    #expect(keychain.readSecretWithConsent() == .found(Data("token".utf8)))
    let consent = queries.all.last!
    #expect(consent[kSecUseAuthenticationUI] == nil && consent[kSecUseAuthenticationContext] == nil)
    #expect(consent[kSecReturnData] as? Bool == true)
}

@Test func keychainItemChangeRereadsTheSecretOnlyThen() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let http = FakeHTTP()
    let claude = source(keychain, http: http)
    #expect(await claude.fetch(home: home.url).plan == "Pro")
    #expect(keychain.secretReads == 1)

    // Unchanged item: one attributes-only look, no second secret read.
    let before = keychain.calls
    #expect(await claude.fetch(home: home.url).plan == "Pro")
    #expect(keychain.secretReads == 1 && keychain.calls == before + 1)

    // Claude Code signed in as someone else; only the item's date says so.
    keychain.secret = .found(Data(#"{"claudeAiOauth":{"accessToken":"kc-other","expiresAt":4102444800000,"subscriptionType":"max"}}"#.utf8))
    keychain.info = .init(modified: signedInAt.addingTimeInterval(60))
    let switched = await claude.fetch(home: home.url)
    #expect(switched.error == nil && switched.plan == "Max")
    #expect(keychain.secretReads == 2)
    #expect(http.requests.map { $0.1["Authorization"] } == ["Bearer kc-token", "Bearer kc-token", "Bearer kc-other"])
}

@Test func keychainTokenIsDroppedWhenKeychainUseIsTurnedOff() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let http = FakeHTTP()
    let allowed = Flag(true)
    let claude = ClaudeQuotaSource(keychain: keychain, keychainAllowed: { allowed.on }, http: http.get)
    #expect(await claude.fetch(home: home.url).error == nil)

    allowed.on = false
    let calls = keychain.calls
    let off = await claude.fetch(home: home.url)
    #expect(off.error == "No Claude sign-in found — run `claude` to sign in.")
    #expect(http.requests.count == 1 && keychain.calls == calls)
}

// MARK: - Turning Keychain use off

@Test func turningKeychainUseOffDropsItsTokenAndReadingAtOnce() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let failing = Flag(false)
    let http = FakeHTTP { _ in failing.on ? (500, "{}") : (200, #"{"five_hour":{"utilization":10}}"#) }
    let allowed = Flag(true)
    let claude = ClaudeQuotaSource(keychain: keychain, keychainAllowed: { allowed.on }, http: http.get)
    #expect(await claude.fetch(home: home.url).plan == "Pro")
    #expect(claude.cachedOrigin == .keychain)

    allowed.on = false
    let calls = keychain.calls
    #expect(claude.forgetKeychainSignIn(), "the reading on the card was a Keychain one and must go too")
    #expect(claude.cachedOrigin == nil, "dropped without waiting for a fetch")
    #expect(keychain.calls == calls, "forgetting doesn't touch the Keychain")

    // Back on: the secret is read again and the old reading isn't replayed.
    allowed.on = true; failing.on = true
    let after = await claude.fetch(home: home.url)
    #expect(keychain.secretReads == 2)
    #expect(after.error == "Claude usage API returned HTTP 500")
    #expect(after.windows.isEmpty && after.plan == nil)
}

@Test func turningKeychainUseOffKeepsAFileSignIn() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, validFile, modified: signedInAt)
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let failing = Flag(false)
    let http = FakeHTTP { _ in failing.on ? (500, "{}") : (200, #"{"five_hour":{"utilization":10}}"#) }
    let claude = source(keychain, http: http)
    #expect(await claude.fetch(home: home.url).plan == "Max")
    #expect(claude.cachedOrigin == .claudeFile)

    #expect(!claude.forgetKeychainSignIn(), "a file sign-in's reading stays on the card")
    #expect(claude.cachedOrigin == .claudeFile)
    failing.on = true
    let dimmed = await claude.fetch(home: home.url)
    #expect(dimmed.error == "Claude usage API returned HTTP 500" && dimmed.windows.count == 1 && dimmed.plan == "Max",
            "the file sign-in's last good reading is still replayed")
    #expect(http.requests.allSatisfy { $0.1["Authorization"] == "Bearer file-new" })
    #expect(keychain.secretReads == 0)
}

/// A poll tells that the setting went off while it ran from a count. The
/// count must move only once the source holds nothing from the Keychain.
@Test func keychainForgetIsCountedAfterTheSourcesForgot() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let allowed = Flag(true)
    let claude = ClaudeQuotaSource(keychain: keychain, keychainAllowed: { allowed.on }, http: FakeHTTP().get)
    #expect(await claude.fetch(home: home.url).plan == "Pro")
    #expect(claude.cachedOrigin == .keychain)
    allowed.on = false
    var counted = 0
    let mayBeShown = QuotaSources.forgetKeychainSignIn(in: [claude]) {
        counted += 1
        #expect(claude.cachedOrigin == nil, "counted before the source forgot")
    }
    #expect(mayBeShown && counted == 1)
}

/// Before the first fetch of a launch the card shows the cached reading, and
/// nothing says which sign-in fetched it: it goes with the Keychain setting.
@Test func turningKeychainUseOffBeforeAnyFetchDropsTheCachedReading() {
    let claude = ClaudeQuotaSource(keychain: FakeKeychain(), keychainAllowed: { false }, http: FakeHTTP().get)
    #expect(claude.forgetKeychainSignIn())
}

@Test func keychainFetchLandingAfterTheSwitchKeepsNothing() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let allowed = Flag(true)
    let failing = Flag(false)
    // The setting goes off while the request is out.
    let http = FakeHTTP { _ in
        if failing.on { return (500, "{}") }
        allowed.on = false
        return (200, #"{"five_hour":{"utilization":10}}"#)
    }
    let claude = ClaudeQuotaSource(keychain: keychain, keychainAllowed: { allowed.on }, http: http.get)
    #expect(await claude.fetch(home: home.url).plan == "Pro")
    #expect(claude.cachedOrigin == nil)

    allowed.on = true; failing.on = true
    let after = await claude.fetch(home: home.url)
    #expect(after.windows.isEmpty && after.plan == nil, "the late reading isn't replayed")
    #expect(keychain.secretReads == 2)
}

// MARK: - Forgetting (Limits turned off)

@Test func forgetDropsTheCachedTokenAndTheLastGoodReading() async {
    let home = Home(); defer { home.remove() }
    let keychain = FakeKeychain(info: .init(modified: signedInAt), secret: .found(keychainRecord))
    let failing = Flag(false)
    let http = FakeHTTP { _ in failing.on ? (500, "{}") : (200, #"{"five_hour":{"utilization":10}}"#) }
    let claude = source(keychain, http: http)
    _ = await claude.fetch(home: home.url)
    _ = await claude.fetch(home: home.url)
    #expect(keychain.secretReads == 1, "the token is cached between fetches")

    failing.on = true
    let dimmed = await claude.fetch(home: home.url)
    #expect(dimmed.error == "Claude usage API returned HTTP 500" && dimmed.windows.count == 1)

    claude.forget()
    let blank = await claude.fetch(home: home.url)
    #expect(keychain.secretReads == 2, "nothing was cached, so the sign-in is read again")
    #expect(blank.error == "Claude usage API returned HTTP 500")
    #expect(blank.windows.isEmpty && blank.plan == nil, "no earlier reading is replayed")
}

@Test func forgetLiftsARetryGateAndTheFailureMemory() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, accountA, modified: signedInAt)
    let http = FakeHTTP { _ in (401, "{}") }
    let claude = source(FakeKeychain(), allowed: false, http: http)
    _ = await claude.fetch(home: home.url)
    #expect(await claude.fetch(home: home.url).error?.contains("next attempt") == true)
    #expect(http.requests.count == 1, "gated")

    claude.forget()
    home.write(ClaudeQuotaSource.claudeFile, accountB, modified: signedInAt.addingTimeInterval(60))
    #expect(!claude.noteSignInChange(home: home.url), "no failure is remembered")
    _ = await claude.fetch(home: home.url)
    #expect(http.requests.count == 2)
}

// MARK: - Request

@Test func usageRequestAsksForModelWindowsAsHeadroom() async throws {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, validFile)
    let http = FakeHTTP()
    _ = await source(FakeKeychain(), allowed: false, http: http).fetch(home: home.url)
    let (url, headers) = try #require(http.requests.first)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.host == "api.anthropic.com" && components.path == "/api/oauth/usage")
    #expect(components.queryItems == [URLQueryItem(name: "cedar_ember", value: "1")])
    // No override: QuotaHTTP.get sends the same "Headroom" user agent as Codex.
    #expect(headers["User-Agent"] == nil)
    #expect(headers["Authorization"] == "Bearer file-new")
}

@Test func badRequestRetriesWithoutTheQuery() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, validFile)
    let http = FakeHTTP { url in url.query == nil ? (200, #"{"seven_day":{"utilization":5}}"#) : (400, "{}") }
    let reading = await source(FakeKeychain(), allowed: false, http: http).fetch(home: home.url)
    #expect(http.requests.map { $0.0.query } == ["cedar_ember=1", nil])
    #expect(reading.windows.map(\.label) == ["Week"])
}

/// The real session refuses redirects, so a 3xx reaches the source as-is.
@Test func redirectStatusIsReportedNotFollowed() async {
    let home = Home(); defer { home.remove() }
    home.write(ClaudeQuotaSource.claudeFile, validFile)
    let http = FakeHTTP { _ in (302, "") }
    let reading = await source(FakeKeychain(), allowed: false, http: http).fetch(home: home.url)
    #expect(reading.error == "Claude usage API returned HTTP 302")
    #expect(http.requests.count == 1)
}

// MARK: - Keychain query shape (fake SecItemCopyMatching)

@Test func keychainQueriesNeverAllowUI() {
    let queries = QueryLog()
    let keychain = SystemClaudeKeychain { query, result in
        queries.add(query as NSDictionary)
        let dict = query as NSDictionary
        if dict[kSecReturnAttributes] as? Bool == true {
            result?.pointee = [kSecAttrModificationDate as String: Date(timeIntervalSince1970: 5)] as CFDictionary
            return errSecSuccess
        }
        return errSecInteractionNotAllowed
    }
    #expect(keychain.itemInfo() == KeychainItemInfo(modified: Date(timeIntervalSince1970: 5)))
    // Default authorize sees no kSecValueRef, so the secret query is never issued.
    #expect(keychain.readSecret() == .needsPrompt)
    let logged = queries.all
    #expect(logged.count == 2)
    for query in logged {
        #expect(query[kSecAttrService] as? String == "Claude Code-credentials")
        #expect(query[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUIFail as String)
        #if canImport(LocalAuthentication)
        #expect((query[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed == true)
        #endif
    }
    #expect(logged[0][kSecReturnData] == nil, "existence check never asks for the secret")
    // readSecret's first query is the fail-closed preflight: attributes + ref,
    // never the secret. It reaches kSecReturnData only once authorized.
    #expect(logged[1][kSecReturnData] == nil, "preflight asks for the ref, not the secret")
    #expect(logged[1][kSecReturnRef] as? Bool == true)
}

// An unauthorized preflight must stop before any kSecReturnData query, so a
// background poll never triggers the sheet even when the item is present.
@Test func preflightUnauthorizedNeverRequestsData() {
    var askedForData = false
    let keychain = SystemClaudeKeychain(authorize: { _ in .notAuthorized }, copyMatching: { query, result in
        if (query as NSDictionary)[kSecReturnData] as? Bool == true { askedForData = true }
        result?.pointee = [kSecAttrModificationDate as String: Date(timeIntervalSince1970: 1)] as CFDictionary
        return errSecSuccess
    })
    #expect(keychain.readSecret() == .needsPrompt)
    #expect(!askedForData, "an unauthorized preflight must not request the secret")
}

// An authorized preflight is what unlocks the actual secret read.
@Test func preflightAuthorizedProceedsToSecret() {
    let keychain = SystemClaudeKeychain(authorize: { _ in .authorized }, copyMatching: { query, result in
        if (query as NSDictionary)[kSecReturnData] as? Bool == true {
            result?.pointee = Data("token".utf8) as CFData
            return errSecSuccess
        }
        return errSecSuccess
    })
    #expect(keychain.readSecret() == .found(Data("token".utf8)))
}

@Test func keychainStatusMapping() {
    func secret(_ status: OSStatus) -> KeychainSecret { SystemClaudeKeychain { _, _ in status }.readSecret() }
    #expect(secret(errSecItemNotFound) == .missing)
    #expect(secret(errSecAuthFailed) == .needsPrompt)
    #expect(secret(errSecUserCanceled) == .needsPrompt)
    #expect(secret(errSecParam) == .failed(errSecParam))
    #expect(SystemClaudeKeychain { _, _ in errSecItemNotFound }.itemInfo() == nil)
}

// Pure-logic checks of the ACL-description parser and partition gate. No
// keychain access: these exercise the hex-plist decoding that decides whether
// a partition ID matches the caller's signing team.
@Test func partitionIDsDecodeFromHexPlist() throws {
    let plist: [String: Any] = ["Partitions": ["apple:", "teamid:ABCD1234"]]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    let hex = data.map { String(format: "%02x", $0) }.joined()
    #expect(KeychainAccessPreflight.partitionIDs(from: hex) == ["apple:", "teamid:ABCD1234"])
    #expect(KeychainAccessPreflight.partitionIDs(from: "zz") == nil, "non-hex is not a plist")
}

@Test func partitionGateMatchesCallerTeamOnly() {
    let ids = ["apple:", "teamid:ABCD1234"]
    let plist = try! PropertyListSerialization.data(fromPropertyList: ["Partitions": ids], format: .binary, options: 0)
    let hex = plist.map { String(format: "%02x", $0) }.joined()
    #expect(KeychainAccessPreflight.evaluatePartition(descriptions: [hex], callerTeam: "ABCD1234") == .allowed)
    #expect(KeychainAccessPreflight.evaluatePartition(descriptions: [hex], callerTeam: "ZZZZ9999") == .rejected)
    // No partition ACLs at all: nothing to match, so the decrypt ACL alone decides.
    #expect(KeychainAccessPreflight.evaluatePartition(descriptions: [], callerTeam: nil) == .allowed)
}

// Runtime check against throwaway items on an ISOLATED temporary keychain.
// Exercises the real production `KeychainAccessPreflight.authorize`, not a
// reimplementation. Items are created with `security add-generic-password -T`,
// the same trusted-application path the gate inspects. No real credential is
// touched, and the process has no GUI, so this observes the gate's return value
// only; it is NOT evidence about a visible sheet on a login-keychain item.
#if os(macOS)
@Test func preflightAuthorizesOnlyATrustedItem() throws {
    let service = "headroom-preflight-test-\(getpid())"
    let temp = NSTemporaryDirectory() + "preflight-test-\(getpid()).keychain-db"
    let pass = "preflight-\(getpid())"
    let originalList = readSearchList()
    defer {
        if let list = originalList { applySearchList(list) }
        _ = sh("security", ["delete-keychain", temp])
    }
    try shCheck("security", ["create-keychain", "-p", pass, temp])
    try shCheck("security", ["set-keychain-settings", "-t", "120", temp])
    try shCheck("security", ["unlock-keychain", "-p", pass, temp])
    // SecItemCopyMatching finds the item only while its keychain is in the search
    // list; restore the original list in defer. The login keychain is untouched.
    if let list = originalList { applySearchList([temp] + list) }
    var handle: SecKeychain?
    temp.withCString { _ = SecKeychainOpen($0, &handle) }
    guard let keychain = handle else { throw CocoaError(.featureUnsupported) }
    let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]

    func addItem(trusted: String) throws {
        _ = sh("security", ["delete-generic-password", "-a", "acct", "-s", service, temp])
        try shCheck("security", ["add-generic-password", "-a", "acct", "-s", service, "-w", "x", "-T", trusted, temp])
    }
    // The ref is fetched with a plain attributes+ref query (no UI-fail) purely to
    // drive the ACL evaluator on a genuine item. Production readSecret sets the
    // no-UI flags; separately observed here, those flags make an unauthorized
    // item simply not visible (errSecItemNotFound), so no secret query is issued.
    // decrypt ACL trusts the running test executable -> authorized (a CLI item
    // carries no partition ACL, so the partition gate is vacuously satisfied, but
    // requirePartition=true still runs both checks on the integrated path).
    try addItem(trusted: selfPath)
    let trustedRef = attributesAndRef(service: service, keychain: keychain)
    #expect(trustedRef != nil, "attributes+ref query returns the item without the secret")
    #expect(trustedRef?[kSecValueRef as String] != nil)
    #expect(KeychainAccessPreflight.authorize(attributes: trustedRef ?? [:], requirePartition: true)
            == .authorized, "self-trusted item must authorize")
    // decrypt ACL trusts only /bin/ls: this executable is not listed -> rejected.
    try addItem(trusted: "/bin/ls")
    let decoyRef = attributesAndRef(service: service, keychain: keychain)
    #expect(KeychainAccessPreflight.authorize(attributes: decoyRef ?? [:], requirePartition: true)
            == .notAuthorized, "an unlisted executable must not authorize")
    // no kSecValueRef at all -> not authorized (fail closed before any read).
    #expect(KeychainAccessPreflight.authorize(attributes: [:], requirePartition: true) == .notAuthorized)
    // Query-policy observation: replay the production no-UI attributes+ref query
    // exactly as readSecret issues it. For an item this executable is not trusted
    // on, that query must not lead to an authorized decision — either it returns
    // no usable ref (item hidden) or the gate rejects it. readSecret only issues
    // the kSecReturnData read after authorize() returns .authorized, so this
    // confirms no secret query can fire for an untrusted item. Headless runner
    // status only; not proof that a GUI app never shows the sheet.
    try addItem(trusted: "/bin/ls")
    let nu = productionNoUIQuery(service: service, keychain: keychain)
    let wouldAuthorize = nu.status == errSecSuccess
        && KeychainAccessPreflight.authorize(attributes: nu.attributes ?? [:], requirePartition: true) == .authorized
    #expect(!wouldAuthorize, "an untrusted item must not authorize under the production no-UI query")
    _ = sh("security", ["delete-generic-password", "-a", "acct", "-s", service, temp])
}

// The production readSecret preflight query, with both no-UI flags. Returns the
// status and, on success, the attribute dictionary so the caller can run the
// real gate on exactly what the app would feed it.
private func productionNoUIQuery(service: String, keychain: SecKeychain) -> (status: OSStatus, attributes: [String: Any]?) {
    let context = LAContext(); context.interactionNotAllowed = true
    var out: CFTypeRef?
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service, kSecReturnAttributes as String: true, kSecReturnRef as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        kSecUseAuthenticationContext as String: context, kSecUseKeychain as String: keychain]
    let s = SecItemCopyMatching(query as CFDictionary, &out)
    return (s, s == errSecSuccess ? (out as? [String: Any]) : nil)
}

private func sh(_ cmd: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/" + cmd); p.arguments = args
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }; p.waitUntilExit(); return p.terminationStatus
}
private func shCheck(_ cmd: String, _ args: [String]) throws {
    if sh(cmd, args) != 0 { throw CocoaError(.featureUnsupported) }
}
private func capture(_ cmd: String, _ args: [String]) -> String? {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/" + cmd); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }; p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
}
private func readSearchList() -> [String]? {
    guard let out = capture("security", ["list-keychains", "-d", "user"]) else { return nil }
    let paths = out.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
    return paths.filter { !$0.isEmpty }
}
private func applySearchList(_ paths: [String]) {
    _ = sh("security", ["list-keychains", "-d", "user", "-s"] + paths)
}
private func attributesAndRef(service: String, keychain: SecKeychain) -> [String: Any]? {
    var out: CFTypeRef?
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service, kSecReturnAttributes as String: true, kSecReturnRef as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne, kSecUseKeychain as String: keychain]
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
    return out as? [String: Any]
}
#endif

private final class QueryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var queries: [NSDictionary] = []
    var all: [NSDictionary] { lock.lock(); defer { lock.unlock() }; return queries }
    func add(_ query: NSDictionary) { lock.lock(); queries.append(query); lock.unlock() }
}

// MARK: - Per-model windows (fixtures)

private func decode(_ json: String) throws -> QuotaReading {
    let response = try JSONDecoder().decode(ClaudeQuotaSource.Response.self, from: Data(json.utf8))
    return ClaudeQuotaSource.map(response, credentials: .init(accessToken: "x", scopes: [], subscriptionType: "max", expiresAt: nil))
}

@Test func usageWithoutModelFieldsKeepsFiveHourAndWeek() throws {
    let reading = try decode("""
    {"five_hour": {"utilization": 31, "resets_at": "2026-11-24T20:30:00+00:00"},
     "seven_day": {"utilization": 12.5, "resets_at": "2026-11-28T00:00:00Z"},
     "seven_day_opus": null, "unknown_field": {"nested": [1, 2]}}
    """)
    #expect(reading.windows.map(\.label) == ["5h", "Week"])
    #expect(reading.windows[1].usedFraction == 0.125)
    #expect(reading.windows.allSatisfy { $0.resetsAt != nil && $0.detail == nil })
}

@Test func usageWithModelWindowsOrdersThemAfterWeek() throws {
    let reading = try decode("""
    {"five_hour": {"utilization": 31},
     "seven_day": {"utilization": 40, "resets_at": "2026-11-28T00:00:00Z"},
     "seven_day_opus": {"utilization": 80, "resets_at": "2026-11-27T00:00:00Z"},
     "seven_day_sonnet": {"utilization": 22, "resets_at": "2026-11-27T00:00:00Z"},
     "limits": [
       {"weekly_scoped": {"model": "claude-haiku-4-5", "utilization": 5, "resets_at": "2026-11-27T00:00:00Z"}},
       {"type": "weekly_scoped", "scope": "All models", "utilization": 41},
       {"weekly_scoped": [{"display_name": "Sonnet", "utilization": 99}, {"name": "Experimental-Long-Name", "used_percent": "7"}]},
       {"something_else": true}, "garbage", 3]}
    """)
    #expect(reading.windows.map(\.label) == ["5h", "Week", "Sonnet", "Opus", "Haiku", "Experim"])
    #expect(reading.windows[1].usedFraction == 0.40, "seven_day wins over the generic scope")
    #expect(reading.windows[2].usedFraction == 0.22, "seven_day_sonnet wins over a scoped Sonnet")
    #expect(reading.windows[3].detail == "Weekly limit for Opus models")
    #expect(reading.windows[5].usedFraction == 0.07)
    #expect(reading.windows.allSatisfy { $0.label.count <= 7 })
}

@Test func genericScopeFillsMissingWeek() throws {
    let reading = try decode("""
    {"five_hour": {"utilization": "bad"},
     "limits": [{"kind": "weekly_scoped", "scope": {"name": "all_models"}, "utilization": 64, "resets_at": 1795000000},
                {"weekly_scoped": {"scope_name": "fable", "utilization": 12}}]}
    """)
    #expect(reading.windows.map(\.label) == ["Week", "Fable"])
    #expect(reading.windows[0].usedFraction == 0.64 && reading.windows[0].resetsAt != nil)
}

@Test func scopeLabelsFitTheColumn() {
    #expect(ClaudeQuotaSource.scope("claude-opus-4-1") == .model("Opus"))
    #expect(ClaudeQuotaSource.scope("Sonnet 4.5") == .model("Sonnet"))
    #expect(ClaudeQuotaSource.scope("All models") == .generic)
    #expect(ClaudeQuotaSource.scope("claude") == nil)
    #expect(ClaudeQuotaSource.scope("research_preview") == .model("Researc"))
}
