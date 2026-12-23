import Foundation
import Synchronization

/// What has left this Mac for one dictation, written at the moment it leaves.
///
/// A dictation can have several versions on its card, each rewritten in a different place. Once
/// one of them went to Claude, the words are no longer only on this Mac, whichever version is
/// showing and whatever became of that rewrite: finished, failed, cancelled or rejected. So the
/// card and the history ask this, and never work it out from Settings or from the version shown.
///
/// `RoutingGenerator` writes here just before it sends, through `current`.
final class SendLog: Sendable {
    struct Sent: Equatable, Sendable {
        var choice: RoutingGenerator.Choice
        /// The request exactly as it was sent.
        var requestJSON: String
    }

    /// The log of the rewrite running in this task.
    @TaskLocal static var current: SendLog?

    private struct State {
        var sent: [Sent] = []
        var isClosed = false
    }

    private let state = Mutex(State())
    private let whole: SendLog?
    private let onSend: (@Sendable (Sent) -> Void)?

    /// `whole` is the dictation this rewrite belongs to: whatever is noted here is noted there.
    /// `onSend` lets the overlay stop saying "on this Mac" as the words go.
    init(partOf whole: SendLog? = nil, onSend: (@Sendable (Sent) -> Void)? = nil) {
        self.whole = whole
        self.onSend = onSend
    }

    /// The latest thing sent. Nil while nothing has left the Mac.
    var last: Sent? { state.withLock { $0.sent.last } }

    /// Call just before sending. Throws, so that nothing is sent, once the log is closed.
    func note(_ sent: Sent) throws {
        try state.withLock {
            guard !$0.isClosed else { throw CancellationError() }
            // Inside the lock: once `close` returns, this has either reached the dictation's
            // log or never will.
            try whole?.note(sent)
            $0.sent.append(sent)
        }
        onSend?(sent)
    }

    /// Takes a note back when it turns out nothing could be sent, such as a missing API key.
    func withdraw(_ sent: Sent) {
        whole?.withdraw(sent)
        state.withLock {
            if let index = $0.sent.lastIndex(of: sent) { $0.sent.remove(at: index) }
        }
    }

    /// The final answer, for the history row. A rewrite still on its way can no longer send
    /// after this, so the row cannot turn false once it is written.
    @discardableResult
    func close() -> Sent? {
        state.withLock {
            $0.isClosed = true
            return $0.sent.last
        }
    }

    /// Runs one rewrite and marks the result with where its own words went.
    @MainActor
    func track(_ rewrite: @MainActor () async throws -> CompiledPrompt) async throws -> CompiledPrompt {
        var compiled = try await Self.$current.withValue(self) { try await rewrite() }
        let sent = last
        compiled = compiled.routed(by: sent?.choice)
        compiled.requestJSON = sent?.requestJSON ?? compiled.requestJSON
        return compiled
    }
}
