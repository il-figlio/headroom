import Foundation

/// What a sign-in change looks like from the outside: the sign-in files'
/// modification times, gathered without opening a file. A cached token is
/// reused only while this is unchanged since it was read, and a credential
/// failure is retried early once it changes.
struct SignInStamp: Equatable, Sendable {
    var claudeFile: Date?
    var anteFile: Date?
}
