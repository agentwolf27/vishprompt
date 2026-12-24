import Foundation

/// Lets one thing borrow the clipboard at a time.
///
/// A paste puts our words on the clipboard for a moment, and reading a selection may send ⌘C;
/// both then put the user's own copy back. If two overlap, the second takes the first one's text
/// for the user's copy, and the real one is lost. Everything that borrows it takes a turn here,
/// and the app has one queue however many inserters it makes.
@MainActor
final class ClipboardTurns {
    static let shared = ClipboardTurns()

    private var latest: Task<Void, Never>?

    /// Runs `use` once every earlier turn is over. Once begun it finishes, even if the caller is
    /// cancelled: giving the clipboard back early makes a slow app paste the user's old copy.
    func take<Value: Sendable>(_ use: @escaping @MainActor () async -> Value) async -> Value {
        let previous = latest
        let turn = Task {
            await previous?.value
            return await use()
        }
        latest = Task { _ = await turn.value }
        return await turn.value
    }
}
