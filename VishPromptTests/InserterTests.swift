import AppKit
import Carbon.HIToolbox
import XCTest
@testable import VishPrompt

/// The inserter against a private pasteboard and a recording key poster, so no real keys are
/// sent and the user's clipboard is never touched.
@MainActor
final class InserterTests: XCTestCase {
    @MainActor
    final class RecordingPoster: KeyEventPosting {
        var chords: [(key: CGKeyCode, flags: CGEventFlags)] = []
        func postChord(key: CGKeyCode, flags: CGEventFlags) async throws {
            chords.append((key, flags))
        }
    }

    @MainActor
    private struct FailingPoster: KeyEventPosting {
        let before: () -> Void
        func postChord(key: CGKeyCode, flags: CGEventFlags) async throws {
            before()
            throw InsertionError.eventCreationFailed
        }
    }

    private var pasteboard: NSPasteboard!
    private var poster: RecordingPoster!
    private let fastRestore = PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3)

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("vishprompt.tests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        poster = RecordingPoster()
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
    }

    private func inserter(secure: Bool = false, trusted: Bool = true) -> Inserter {
        Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster, isTrusted: { trusted }, isSecureInput: { secure })
    }

    private static let returnKeys: Set<CGKeyCode> = [CGKeyCode(kVK_Return), CGKeyCode(kVK_ANSI_KeypadEnter)]

    func testPastePostsOnlyCommandVAndNeverReturn() async throws {
        pasteboard.setString("the user's own copy", forType: .string)
        // Multi-line text is where a careless inserter would reach for Return.
        try await inserter().insert("line one\nline two\n", strategy: .paste)

        XCTAssertEqual(poster.chords.count, 1)
        let chord = try XCTUnwrap(poster.chords.first)
        XCTAssertEqual(chord.key, KeycodeResolver.keyCode(for: "v") ?? KeycodeResolver.qwertyV)
        XCTAssertEqual(chord.flags, .maskCommand)
        XCTAssertFalse(poster.chords.contains { Self.returnKeys.contains($0.key) }, "Return must never be posted")
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy", "the clipboard is put back")
    }

    func testShiftInsertAlsoNeverPostsReturn() async throws {
        try await inserter().insert("text\n", strategy: .pasteShiftInsert)
        XCTAssertEqual(poster.chords.map(\.key), [CGKeyCode(kVK_Help)])
        XCTAssertFalse(poster.chords.contains { Self.returnKeys.contains($0.key) })
    }

    /// "Paste again", the menu bar and the setup window each have an inserter of their own. Without
    /// one queue for them all, the second takes the first one's words for the user's own copy.
    func testAPasteWaitsForOneStartedElsewhere() async throws {
        pasteboard.setString("the user's own copy", forType: .string)
        var beforeSecond: String?
        let first = inserter(), second = inserter()
        let a = Task { try await first.insert("dictated words", strategy: .paste) }
        while poster.chords.isEmpty { await Task.yield() }
        let b = Task {
            try await second.insert("pasted again", strategy: .paste, confirm: { [pasteboard] in
                beforeSecond = pasteboard?.string(forType: .string)
            })
        }
        try await a.value
        try await b.value

        XCTAssertEqual(beforeSecond, "the user's own copy", "the second starts once the first has given the clipboard back")
        XCTAssertEqual(poster.chords.count, 2)
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")
    }

    /// Reading a selection sends ⌘C and puts the clipboard back, so it takes its turn too.
    func testReadingASelectionWaitsForAPaste() async throws {
        pasteboard.setString("the user's own copy", forType: .string)
        let app = SelectionReaderTests.FakeApp(pasteboard: pasteboard, copies: "the selected text")
        let reader = SelectionReader(pasteboard: pasteboard, poster: app, isSecureInput: { false },
                                     accessibilitySelection: { nil }, copyTimeout: .milliseconds(100))
        let inserter = inserter()
        let paste = Task { try await inserter.insert("dictated words", strategy: .paste) }
        while poster.chords.isEmpty { await Task.yield() }
        let selection = await reader.read()
        try await paste.value

        XCTAssertEqual(selection, .text("the selected text"))
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")
    }

    func testAPasteWaitsForASelectionBeingRead() async throws {
        pasteboard.setString("the user's own copy", forType: .string)
        let app = SelectionReaderTests.FakeApp(pasteboard: pasteboard, copies: "the selected text")
        app.delay = .milliseconds(60)
        var pastedMeanwhile = 0
        app.onAnswer = { [poster] in pastedMeanwhile = poster?.chords.count ?? -1 }
        let reader = SelectionReader(pasteboard: pasteboard, poster: app, isSecureInput: { false },
                                     accessibilitySelection: { nil }, copyTimeout: .milliseconds(200))
        let read = Task { await reader.read() }
        while app.chords.isEmpty { await Task.yield() }
        try await inserter().insert("dictated words", strategy: .paste)
        let selection = await read.value

        XCTAssertEqual(selection, .text("the selected text"))
        XCTAssertEqual(pastedMeanwhile, 0, "nothing is pasted while the selection is being read")
        XCTAssertEqual(poster.chords.count, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")
    }

    /// The wait for another paste is long enough to switch apps in.
    func testPastingAgainNeverLandsInAnAppThatCameForwardMeanwhile() async throws {
        pasteboard.setString("the user's own copy", forType: .string)
        var front: pid_t = 100
        let again = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster, isTrusted: { true },
                             isSecureInput: { false }, modifiersHeld: { [] }, frontApp: { front })
        let first = Task { try await inserter().insert("dictated words", strategy: .paste) }
        while poster.chords.isEmpty { await Task.yield() }
        let second = Task { try await again.paste("pasted again", into: 100) }
        front = 200
        try await first.value
        do {
            try await second.value
            XCTFail("expected appChanged")
        } catch {
            XCTAssertEqual((error as? InsertionError).map { "\($0)" }, "appChanged")
        }
        XCTAssertEqual(poster.chords.count, 1)
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")

        try await again.paste("pasted again", into: 200)
        XCTAssertEqual(poster.chords.count, 2)
    }

    /// History's own "Paste again". The refusal leaves the words marked; a plain copy after it would
    /// undo that.
    func testHistoryPasteAgainOntoAPasswordFieldKeepsTheMarkedCopy() async {
        var plain: [String] = [], marked: [String] = []
        let secure = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                              isTrusted: { true }, isSecureInput: { true }, modifiersHeld: { [] }, frontApp: { 1 })
        let reuse = HistoryReuse(inserter: secure) { if $1 { marked.append($0) } else { plain.append($0) } }
        await reuse.paste("an old dictation", into: 1, named: "Safari")
        XCTAssertEqual(plain + marked, [])
        XCTAssertEqual(pasteboard.string(forType: .string), "an old dictation")
        XCTAssertTrue(pasteboard.types?.contains(ClipboardReader.concealedType) ?? false)
        XCTAssertNotNil(reuse.message)

        await reuse.paste("an old dictation", into: 2, named: "Safari")
        XCTAssertEqual(plain, [], "another app came forward, with a password field in it")
        XCTAssertEqual(marked, ["an old dictation"])
        XCTAssertTrue(poster.chords.isEmpty)
    }

    func testHistoryPasteAgainThatFailsElsewhereCopiesPlainly() async {
        var plain: [String] = [], marked: [String] = []
        let open = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                            isTrusted: { true }, isSecureInput: { false }, modifiersHeld: { [] }, frontApp: { 1 })
        let reuse = HistoryReuse(inserter: open) { if $1 { marked.append($0) } else { plain.append($0) } }
        await reuse.paste("an old dictation", into: 2, named: "Safari")
        XCTAssertEqual(plain, ["an old dictation"])
        XCTAssertEqual(marked, [])
    }

    func testSecureInputLeavesAMarkedEntryAndPostsNothing() async {
        do {
            try await inserter(secure: true).insert("a secret the user copied", strategy: .paste)
            XCTFail("expected secureInputActive")
        } catch {
            XCTAssertEqual((error as? InsertionError).map { "\($0)" }, "secureInputActive")
        }
        XCTAssertTrue(poster.chords.isEmpty)
        XCTAssertEqual(pasteboard.string(forType: .string), "a secret the user copied")
        let types = Set(pasteboard.types ?? [])
        XCTAssertTrue(types.contains(ClipboardReader.concealedType), "clipboard managers must skip it")
        XCTAssertTrue(types.contains(ClipboardReader.transientType))
        // And Smart Paste itself refuses to read it back.
        XCTAssertEqual(ClipboardReader.read(from: pasteboard), .refused(.concealed))
    }

    /// The field takes the keyboard while the paste waits for held keys, and nothing on screen could
    /// say that the clipboard changed.
    func testAPasswordFieldDuringTheWaitLeavesTheClipboardAloneWhenAsked() async throws {
        pasteboard.clearContents()
        pasteboard.setString("the user's own copy", forType: .string)
        var secure = false, held: CGEventFlags = .maskShift
        let waiting = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                               isTrusted: { true }, isSecureInput: { secure },
                               modifiersHeld: { defer { secure = true; held = [] }; return held }, frontApp: { 1 })
        do {
            try await waiting.paste("an old dictation", into: 1, leavesCopy: { false })
            XCTFail("expected secureInputActive")
        } catch {
            XCTAssertEqual((error as? InsertionError).map { "\($0)" }, "secureInputActive")
        }
        XCTAssertTrue(poster.chords.isEmpty)
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")
    }

    /// A refusal in the middle of a paste gives its turn back, or nothing could be pasted again.
    func testAPasteStillWorksAfterOneRefusedDuringTheWait() async throws {
        var secure = false, held: CGEventFlags = .maskShift
        let waiting = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                               isTrusted: { true }, isSecureInput: { secure },
                               modifiersHeld: { defer { secure = true; held = [] }; return held }, frontApp: { 1 })
        do {
            try await waiting.paste("refused", into: 1)
            XCTFail("expected secureInputActive")
        } catch {}
        XCTAssertTrue(poster.chords.isEmpty)
        let open = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                            isTrusted: { true }, isSecureInput: { false }, modifiersHeld: { [] }, frontApp: { 1 })
        try await open.paste("the next one", into: 1)
        XCTAssertEqual(poster.chords.count, 1)
    }

    /// Something new was copied while the keystroke was being sent. Giving back the older copy would
    /// throw it away.
    func testAFailedPasteLeavesANewerCopyAlone() async {
        pasteboard.setString("the user's own copy", forType: .string)
        let failing = FailingPoster { [pasteboard] in
            pasteboard?.clearContents()
            pasteboard?.setString("copied meanwhile", forType: .string)
        }
        await failToPaste(with: failing)
        XCTAssertEqual(pasteboard.string(forType: .string), "copied meanwhile")
    }

    func testAFailedPasteGivesTheClipboardBack() async {
        pasteboard.setString("the user's own copy", forType: .string)
        await failToPaste(with: FailingPoster {})
        XCTAssertEqual(pasteboard.string(forType: .string), "the user's own copy")
    }

    private func failToPaste(with poster: FailingPoster) async {
        let failing = Inserter(policy: fastRestore, pasteboard: pasteboard, poster: poster,
                               isTrusted: { true }, isSecureInput: { false }, modifiersHeld: { [] })
        do {
            try await failing.insert("dictated words", strategy: .paste)
            XCTFail("expected eventCreationFailed")
        } catch {
            XCTAssertEqual((error as? InsertionError).map { "\($0)" }, "eventCreationFailed")
        }
    }

    func testUntrustedPostsNothing() async {
        do {
            try await inserter(trusted: false).insert("hello", strategy: .paste)
            XCTFail("expected notTrusted")
        } catch {}
        XCTAssertTrue(poster.chords.isEmpty)
    }
}
