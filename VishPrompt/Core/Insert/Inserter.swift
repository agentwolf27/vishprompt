import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// How text should reach the focused field.
enum InsertionStrategy: String, Codable, Sendable, CaseIterable {
    /// Clipboard plus a synthesised paste chord. Works nearly everywhere.
    case paste
    /// Shift+Insert instead of ⌘V, for Electron terminals that treat ⌘V as an image paste.
    case pasteShiftInsert
    /// Replace the Accessibility selection directly, leaving the clipboard untouched.
    case accessibility
    /// Synthesise the characters one at a time. Slow; the last resort.
    case typing
}

enum InsertionError: Error, LocalizedError {
    case notTrusted
    case secureInputActive
    case accessibilityRefused
    case eventCreationFailed
    /// Another app came to the front while the paste waited its turn.
    case appChanged

    var errorDescription: String? {
        switch self {
        case .notTrusted:
            "VishPrompt can't paste without Accessibility permission. Grant it in Setup"
        case .secureInputActive:
            "This field has secure input on, so nothing can be typed into it. The text is on your clipboard: press ⌘V somewhere else"
        case .accessibilityRefused:
            "That app wouldn't accept the text"
        case .eventCreationFailed:
            "macOS wouldn't let VishPrompt send the paste keystroke"
        case .appChanged:
            "Another app came to the front first"
        }
    }
}

/// Sends the synthetic paste chord. A seam so tests can record exactly which keys were posted
/// (in particular, that Return never is) without sending real events.
@MainActor
protocol KeyEventPosting {
    func postChord(key: CGKeyCode, flags: CGEventFlags) async throws
}

/// Puts text into whatever field is focused, then leaves the user's clipboard exactly as it was.
@MainActor
final class Inserter {
    private let policy: PasteRestorePolicy
    private let pasteboard: NSPasteboard
    private let poster: any KeyEventPosting
    private let isTrusted: () -> Bool
    private let isSecureInput: () -> Bool
    private let modifiersHeld: () -> CGEventFlags
    private let frontApp: () -> pid_t?
    /// Shared with everything else that borrows the clipboard.
    let turns: ClipboardTurns
    /// Marks our own pasteboard entry so we never restore over someone else's copy.
    private static let sessionType = NSPasteboard.PasteboardType("com.vish.visprflow.session")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    /// Everything but `policy` is injectable for tests, which use a private named pasteboard
    /// and a recording poster so they never touch the user's clipboard or keyboard.
    init(
        policy: PasteRestorePolicy = .default,
        pasteboard: NSPasteboard = .general,
        poster: any KeyEventPosting = SystemKeyPoster(),
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        isSecureInput: @escaping () -> Bool = { SecureInput.isActive },
        modifiersHeld: @escaping () -> CGEventFlags = { CGEventSource.flagsState(.combinedSessionState) },
        frontApp: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        turns: ClipboardTurns = .shared
    ) {
        self.frontApp = frontApp
        self.turns = turns
        self.modifiersHeld = modifiersHeld
        self.policy = policy
        self.pasteboard = pasteboard
        self.poster = poster
        self.isTrusted = isTrusted
        self.isSecureInput = isSecureInput
    }

    /// A password field has the keyboard. Nothing can be typed there, and words said beside it may
    /// be private.
    var isBesidePasswordField: Bool { isSecureInput() }

    /// Inserts `text`, choosing the mechanism the target app tolerates.
    ///
    /// It waits its turn for the clipboard, and once begun it finishes: see `ClipboardTurns`.
    ///
    /// `confirm` is asked just before anything is changed; what it throws is thrown here, with
    /// the clipboard untouched. `onPosted` is called the moment the paste keystroke is sent,
    /// which is when the text lands: the clipboard restore after it is not latency the user feels.
    ///
    /// A password field refuses the text, and it stays on the clipboard unless `leavesCopy` says no:
    /// then the clipboard keeps what it had.
    func insert(
        _ text: String,
        strategy: InsertionStrategy,
        leavesCopy: @escaping @MainActor () -> Bool = { true },
        confirm: @escaping @MainActor () throws -> Void = {},
        onPosted: @escaping @MainActor () -> Void = {}
    ) async throws {
        let outcome: Result<Void, any Error> = await turns.take {
            do {
                try confirm()
                try await self.perform(text, strategy: strategy, leavesCopy: leavesCopy, confirm: confirm, onPosted: onPosted)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        try outcome.get()
    }

    /// Pastes `text` into the app `pid`, and nowhere else. The paste may wait for another one, and
    /// the user is free to switch apps meanwhile: then it throws `appChanged` and changes nothing.
    func paste(_ text: String, into pid: pid_t?, leavesCopy: @escaping @MainActor () -> Bool = { true }) async throws {
        try await insert(text, strategy: .paste, leavesCopy: leavesCopy, confirm: { [frontApp] in
            guard frontApp() == pid else { throw InsertionError.appChanged }
        })
    }

    private func perform(
        _ text: String,
        strategy: InsertionStrategy,
        leavesCopy: @MainActor () -> Bool,
        confirm: @MainActor () throws -> Void,
        onPosted: @MainActor () -> Void
    ) async throws {
        guard !text.isEmpty else { return }
        guard isTrusted() else { throw InsertionError.notTrusted }
        try refusePasswordField(text, leavesCopy: leavesCopy)

        switch strategy {
        case .accessibility:
            do {
                try insertViaAccessibility(text)
            } catch {
                Log.insert.info("Accessibility insert refused; falling back to paste")
                try await paste(text, chord: .commandV, leavesCopy: leavesCopy, confirm: confirm, onPosted: onPosted)
            }
        case .paste:
            try await paste(text, chord: .commandV, leavesCopy: leavesCopy, confirm: confirm, onPosted: onPosted)
        case .pasteShiftInsert:
            try await paste(text, chord: .shiftInsert, leavesCopy: leavesCopy, confirm: confirm, onPosted: onPosted)
        case .typing:
            try type(text)
        }
    }

    /// Throws if a password field has the keyboard. The words are left on the clipboard so the user
    /// can paste them, but marked so clipboard managers do not keep them: a Smart Paste can carry a
    /// secret the user copied, and the entry would otherwise outlive the moment.
    private func refusePasswordField(_ text: String, leavesCopy: @MainActor () -> Bool) throws {
        guard isSecureInput() else { return }
        if leavesCopy() { TextRescue.copy(text, to: pasteboard, concealed: true) }
        throw InsertionError.secureInputActive
    }

    // MARK: Accessibility

    /// Replaces the focused element's selection. Leaves the clipboard alone, but many apps
    /// (terminals, most Electron views, web content) either refuse it or apply it wrongly.
    private func insertViaAccessibility(_ text: String) throws {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.25)

        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused as! AXUIElement?
        else { throw InsertionError.accessibilityRefused }

        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue
        else { throw InsertionError.accessibilityRefused }

        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
        else { throw InsertionError.accessibilityRefused }

        Log.insert.info("Inserted \(text.count) characters through Accessibility")
    }

    // MARK: Paste

    private enum PasteChord {
        case commandV
        case shiftInsert
    }

    private func paste(
        _ text: String,
        chord: PasteChord,
        leavesCopy: @MainActor () -> Bool,
        confirm: @MainActor () throws -> Void,
        onPosted: @MainActor () -> Void
    ) async throws {
        await waitForModifiersToClear()
        // Nothing waits between here and the keystroke. A password field may have taken the keyboard
        // during the wait.
        try confirm()
        try refusePasswordField(text, leavesCopy: leavesCopy)

        let pasteboard = self.pasteboard
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        let owner = PasteOwner(text: text)
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, Self.sessionType, Self.transientType], owner: owner)
        // Clipboard managers honour these markers and skip the entry entirely.
        pasteboard.setString("", forType: Self.transientType)
        // Read after the last write, not from clearContents(): declareTypes bumps the count
        // again, so the clearContents() value never matched and every paste concluded that
        // someone else had written to the clipboard, leaving the user's copy unrestored.
        let ourChangeCount = pasteboard.changeCount

        do {
            try await postPasteChord(chord)
        } catch {
            // The clipboard has already been cleared at this point. Failing without putting the
            // user's own content back would silently destroy whatever they had copied. Anything put
            // there since is newer, and stays.
            if pasteboard.changeCount == ourChangeCount { snapshot.restore(to: pasteboard) }
            Log.insert.error("Paste chord failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        let postedAt = ContinuousClock.now
        onPosted()

        // Wait for the target app to actually read our data, then restore.
        while true {
            let elapsed = Trace.milliseconds(ContinuousClock.now - postedAt) / 1000
            let lastReceipt = owner.lastReadAt.map { Trace.milliseconds(ContinuousClock.now - $0) / 1000 }
            let changed = pasteboard.changeCount != ourChangeCount

            switch policy.decide(elapsed: elapsed, lastReceipt: lastReceipt, pasteboardChanged: changed) {
            case let .wait(interval):
                // `try await` rather than `try?`: swallowing cancellation here would turn the
                // loop into a busy-spin on the main actor for the rest of the maximum wait.
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    snapshot.restore(to: pasteboard)
                    return
                }
            case .abandon:
                Log.insert.info("Pasteboard changed under us; leaving the newer contents in place")
                return
            case .restore:
                if pasteboard.changeCount == ourChangeCount {
                    snapshot.restore(to: pasteboard)
                    NotificationCenter.default.post(name: .vishpromptWroteClipboard, object: nil)
                    Log.insert.info("Inserted \(text.count) characters and restored the clipboard\(owner.wasRead ? "" : " (no read receipt)")")
                }
                return
            }
        }
    }

    /// Physical modifiers that would corrupt a synthetic ⌘V. Shift is the dangerous one:
    /// it is the verbatim trigger, so it is often still held when the paste fires, and ⌘⇧V is
    /// "Paste and Match Style" in most apps.
    private static let contaminatingFlags: CGEventFlags = [.maskShift, .maskControl, .maskAlternate]

    /// Waits briefly for the user to let go of any modifier that would change what ⌘V means.
    private func waitForModifiersToClear() async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        while ContinuousClock.now < deadline {
            if modifiersHeld().intersection(Self.contaminatingFlags).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Log.insert.info("Pasting with a modifier still held; the chord sets its own flags explicitly")
    }

    private func postPasteChord(_ chord: PasteChord) async throws {
        let key: CGKeyCode
        let flags: CGEventFlags
        switch chord {
        case .commandV:
            key = KeycodeResolver.keyCode(for: "v") ?? KeycodeResolver.qwertyV
            flags = .maskCommand
        case .shiftInsert:
            key = CGKeyCode(kVK_Help) // Insert shares its keycode with Help on Apple layouts.
            flags = .maskShift
        }
        try await poster.postChord(key: key, flags: flags)
    }

    // MARK: Typing

    /// Synthesises the text as unicode key events. Layout independent and clipboard free, but
    /// slow and unsafe in terminals, where a newline is Enter. Used only as a fallback.
    private func type(_ text: String) throws {
        guard let source = CGEventSource(stateID: .combinedSessionState) else {
            throw InsertionError.eventCreationFailed
        }
        // CGEventKeyboardSetUnicodeString takes a bounded buffer, so send it in chunks that
        // never split a surrogate pair.
        for chunk in text.chunkedUTF16(maxUnits: 16) {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            else { throw InsertionError.eventCreationFailed }
            var units = chunk
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            down.post(tap: .cgAnnotatedSessionEventTap)
            up.post(tap: .cgAnnotatedSessionEventTap)
            usleep(1_500)
        }
        Log.insert.info("Typed \(text.count) characters")
    }
}

// MARK: - Posting the chord

/// Posts real key events.
@MainActor
struct SystemKeyPoster: KeyEventPosting {
    func postChord(key: CGKeyCode, flags: CGEventFlags) async throws {
        // A private source does not inherit the hardware modifier state the way
        // `.combinedSessionState` does, so the chord is exactly what we set below.
        guard let source = CGEventSource(stateID: .privateState) else {
            throw InsertionError.eventCreationFailed
        }
        // Suppress local keyboard events for a moment so a key the user is still holding
        // cannot combine with our synthetic chord.
        source.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        else { throw InsertionError.eventCreationFailed }

        down.flags = flags
        up.flags = flags
        down.post(tap: .cgAnnotatedSessionEventTap)
        // Some Electron and Java apps drop a chord whose down and up land in the same run
        // loop turn, so leave a gap. Async rather than usleep: this is the main actor.
        try? await Task.sleep(for: .milliseconds(8))
        up.post(tap: .cgAnnotatedSessionEventTap)
    }
}

// MARK: - Pasteboard promise owner

/// Serves our text lazily and records when someone asked for it. That read is the signal the
/// paste actually landed, which is far more reliable than a fixed delay.
private final class PasteOwner: NSObject, NSPasteboardTypeOwner {
    private let text: String
    private(set) var lastReadAt: ContinuousClock.Instant?
    private(set) var wasRead = false

    init(text: String) {
        self.text = text
    }

    func pasteboard(_ sender: NSPasteboard?, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .string {
            sender?.setString(text, forType: .string)
        }
        wasRead = true
        lastReadAt = ContinuousClock.now
    }
}

// MARK: - Snapshot

/// Everything the pasteboard held, so it can be put back byte for byte.
struct PasteboardSnapshot {
    /// An ordered list per item: readers pick a flavour by declared order, so restoring in
    /// dictionary order could hand back RTF where the original handed back plain text.
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    var isEmpty: Bool { items.isEmpty }

    static func capture(from pasteboard: NSPasteboard) -> PasteboardSnapshot {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type: type, data: $0) }
            }
        }
        return PasteboardSnapshot(items: items)
    }

    @MainActor
    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { contents -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for entry in contents {
                item.setData(entry.data, forType: entry.type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

// MARK: - Chunking

extension String {
    /// UTF-16 chunks that never split a surrogate pair.
    func chunkedUTF16(maxUnits: Int) -> [[UniChar]] {
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        for character in self {
            let units = Array(String(character).utf16)
            if current.count + units.count > maxUnits, !current.isEmpty {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
