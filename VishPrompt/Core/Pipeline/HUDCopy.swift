import AppKit
import Foundation

/// The words the overlay uses when something does not go to plan.
///
/// Every message names what happened and what to do next, and every ending that does not
/// insert leaves the text somewhere the user can get it: a dictation that vanished after two
/// seconds is lost work, and the history database is not something anyone can see yet.
enum HUDCopy {
    /// How long an error card stays up: until the next key-down, or this long. Six seconds,
    /// from the v2 concept: long enough to read a cause and its way out once.
    static let rescueDuration: TimeInterval = 6.0

    static func focusMoved(to destination: String, isPaste: Bool) -> String {
        isPaste
            ? "\(destination) isn't in front any more, so nothing was pasted. Your clip is still on the clipboard."
            : "\(destination) isn't in front any more, so nothing was inserted. Copied: press ⌘V where you want it."
    }

    static func previewExpired(isPaste: Bool) -> String {
        isPaste
            ? "The preview closed after 90 seconds unanswered. Your clip is still on the clipboard."
            : "The preview closed after 90 seconds unanswered. Copied: press ⌘V where you want it."
    }

    /// Ends a message with a full stop if it has no closing punctuation.
    static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, !".!?".contains(last) else { return trimmed }
        return trimmed + "."
    }

    /// A failure after the words were transcribed. The raw transcript has been copied.
    static func failedWithWordsCopied(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return "\(trimmed). Your words are copied: press ⌘V, or hold the key to try again."
    }

    static let noTextInImage = "No text found: the image on your clipboard looks like a photo or a chart with no words in it. Copy a screenshot that shows the error, or say what went wrong and VishPrompt will send just that."

    static let noTextUsedWords = "No text found in the screenshot, so only your words are used."

    static func readLines(_ count: Int) -> String {
        "Read \(count) line\(count == 1 ? "" : "s") of text on this Mac. The image itself was not sent."
    }

    /// An insert that failed for a reason other than secure input. The text has been copied.
    static func insertFailed(_ reason: String, isPaste: Bool) -> String {
        let trimmed = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return isPaste
            ? "\(trimmed). Nothing was pasted, and your clip is still on the clipboard."
            : "\(trimmed). Copied: press ⌘V where you want it."
    }

    /// Recordings at least this long are transcribed and kept even when cancelled: half a
    /// minute of talking is too much to lose to a stray Escape.
    static let keepCancelledAfter: TimeInterval = 30

    static func keepsCancelled(seconds: TimeInterval) -> Bool { seconds >= keepCancelledAfter }

    static let cancelledKept = "Cancelled. It was over 30 seconds, so the transcript is kept in History and copied: press ⌘V to get it back."

    static let nothingToPasteAgain = "Nothing to paste again: there is no dictation in History."

    static let nothingToCopy = "Nothing to copy: there is no dictation in History."

    static let historyUnreadableForCopy = "Couldn't copy: your last dictation couldn't be read from History."

    static let historyUnreadable = "Couldn't paste again: your last dictation couldn't be read from History."

    static let emptyClipboard = "Nothing to paste: your clipboard holds no text right now. Copy something, then hold fn and press V again."

    static func providerFailed(_ provider: ProviderChoice, reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return "Couldn't reach \(provider.displayName) (\(trimmed)). Return pastes the clip unchanged."
    }

    /// Where the rewrite is running, for the header while it works.
    static func providerLabel(_ choice: RoutingGenerator.Choice) -> String {
        let place = switch choice.provider {
        case .local: "on this Mac"
        case .subscription: "via your Claude subscription"
        case .apiKey: "via the Anthropic API"
        }
        return choice.escalated ? "\(place), because you corrected yourself" : place
    }

    /// Where the words went, for the line under a preview.
    static func source(for provider: ProviderChoice?, escalated: Bool = false) -> String {
        guard let provider, provider != .local else { return "Stayed on this Mac." }
        let line = "Sent your words to \(provider.destinationPhrase)."
        return escalated ? line + " You corrected yourself, so a model resolved it." : line
    }

    /// The same line under a version made on this Mac, when another version of the same
    /// dictation was sent, even if that rewrite never finished.
    static func sourceOfAnotherVersion(_ provider: ProviderChoice) -> String {
        "Sent your words to \(provider.destinationPhrase) for another version."
    }

    /// `failed` is a request that may have arrived although no answer came back.
    static func pasteSource(for provider: ProviderChoice?, rewritten: Bool, isEdit: Bool = false, failed: Bool = false) -> String {
        guard rewritten, let provider, provider != .local else { return "Stayed on this Mac." }
        let what = isEdit ? "selected" : "copied"
        if failed {
            return "The \(what) text, with known secret shapes removed, and your instruction may have reached \(provider.destinationPhrase)."
        }
        return "Sent the \(what) text, with known secret shapes removed, and your instruction to \(provider.destinationPhrase)."
    }

    /// Under a preview that was asked for Technical and did not get it: either the rewrite ran
    /// on this Mac, whose cleanup cannot name anything, or a model's rewrite failed a check and
    /// a lower level stands in. Says so rather than letting the user think it worked. A raw
    /// fallback has its own line.
    static func technicalNote(attempted: EditLevel, provider: ProviderChoice, level: EditLevel, usedRawFallback: Bool) -> String? {
        guard attempted == .technical else { return nil }
        guard provider == .local else {
            guard level != .technical, !usedRawFallback else { return nil }
            let what = level == .light ? "only cleaned up" : "the \(level.displayName) version"
            return "The technical rewrite failed a check, so this is \(what). Esc, then say it again to retry."
        }
        guard !usedRawFallback else { return nil }
        return "Technical terms need a model, and rewrites run on this Mac, so this is only cleaned up. Choose a model in Settings → Where the rewrite runs."
    }

    static let rawFallback = "The rewrite failed a check, so this is exactly what you said."

    /// The lines under a screenshot prompt: what was read, what became of the rewrite, and what
    /// was removed. `provider` is nil when no words were sent to a rewrite.
    static func fixNotes(_ result: ScreenshotPromptResult, showingWithout: Bool, attempted: EditLevel, provider: ProviderChoice?) -> [String] {
        var notes: [String] = []
        if result.lineCount == 0 {
            notes.append(noTextUsedWords)
        } else if showingWithout {
            notes.append("Without the screenshot text. Tab puts it back.")
        } else {
            notes.append(readLines(result.lineCount))
        }
        if let provider, let note = technicalNote(attempted: attempted, provider: provider, level: result.level, usedRawFallback: result.usedRawFallback) {
            notes.append(note)
        }
        if result.usedRawFallback { notes.append(rawFallback) }
        if let secrets = result.secretsNote, !showingWithout { notes.append(secrets) }
        return notes
    }

    /// An edit whose rewrite failed: nothing in the app was touched.
    static func editProviderFailed(_ provider: ProviderChoice, reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return "Couldn't reach \(provider.displayName) (\(trimmed)). Your selection is unchanged."
    }
}

extension ProviderChoice {
    /// "your Claude subscription", for sentences about where text went.
    var destinationPhrase: String {
        switch self {
        case .local: "this Mac"
        case .subscription: "your Claude subscription"
        case .apiKey: "the Anthropic API"
        }
    }
}

/// Puts text where the user can get it back after an ending that did not insert.
enum TextRescue {
    /// `concealed` marks the entry as a secret, so clipboard managers do not keep it: these words
    /// may be private, and an entry in one would outlive the moment.
    @MainActor
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general, concealed: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pasteboard.clearContents()
        if concealed {
            pasteboard.declareTypes([.string, ClipboardReader.concealedType, ClipboardReader.transientType], owner: nil)
            pasteboard.setString("", forType: ClipboardReader.concealedType)
            pasteboard.setString("", forType: ClipboardReader.transientType)
        }
        pasteboard.setString(text, forType: .string)
        NotificationCenter.default.post(name: .vishpromptWroteClipboard, object: nil)
    }
}
