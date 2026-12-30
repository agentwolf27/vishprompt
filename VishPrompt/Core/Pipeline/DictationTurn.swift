import Foundation

/// Everything that belongs to one dictation, from key-down to its history row.
///
/// The next dictation can start while this one is still being transcribed, rewritten or
/// inserted. It gets a `DictationTurn` of its own, so work finishing late carries its own details
/// along instead of reading, or changing, those of the dictation that replaced it. Only the turn
/// that is `DictationController.current` may touch the overlay.
@MainActor
final class DictationTurn {
    private static var started = 0
    /// Counts up, so the live preview can tell which of two dictations is the newer.
    let number: Int
    init() {
        Self.started += 1
        number = Self.started
    }

    var trace = Trace()
    var startedAt: Date?
    /// What started it, for the history row and the log.
    var startSource: StartSource = .fnHold
    /// The app in front at key-down, and the slower look at it that runs while the user speaks.
    var capturedContext = FocusContext.unknown
    var contextTask: Task<FocusContext, Never>?
    /// The app in front at key-down, named while listening so the user sees where it will go.
    var listeningApp: String?
    /// Which app or site it went to: the bundle id from key-down, the browser host once the slow
    /// context is joined. Written to the history row.
    var recordedIdentity = AppIdentity.unknown
    /// Set when V turned this into a Smart Paste: reads the clipboard as it was then.
    var pasteRead: Task<ClipContent, Never>?
    /// Set when R turned this into an edit of the selection: reads it as it was then.
    var editRead: Task<SelectionContent, Never>?
    /// Live transcript from the streaming model, shown in the overlay while the user speaks.
    var livePartial = ""
    /// Set when this is a screenshot turned into a prompt, so History can say "Screenshot fix".
    var isScreenshotFix = false
    /// What happened on the preview card, for the history row.
    var previewSignals = PreviewSignals()

    /// Where any version of these words was sent. History asks it even when the dictation was
    /// dropped before a card existed.
    let sends = SendLog()
    /// Where it was headed, once known, and what it was rewritten to, if that finished.
    var destination: Destination?
    var compiled: CompiledPrompt?
    /// A password field had the keyboard at some moment while these words were said, finished or
    /// dropped. If nobody accepted them they are not saved, and a copy handed back is marked as
    /// secret.
    var wasBesidePasswordField = false
    /// A password field refused these words, and they were not left on the clipboard because the
    /// overlay was saying it holds a newer dictation's.
    var isKeptOffClipboard = false
    /// It has its history row. Each dictation gets one at most.
    var isSaved = false
}
