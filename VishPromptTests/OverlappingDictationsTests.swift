import AppKit
import GRDB
import Synchronization
import XCTest
@testable import VishPrompt

/// A dictation takes a moment to finish after the key comes up, and the next one can start in
/// that moment. Each test starts a second dictation while the first is at one particular step,
/// lets the first finish late, and checks that it changed nothing of the second's.
///
/// The fakes ignore cancellation unless told otherwise: the worst case, where late work finishes.
@MainActor
final class OverlappingDictationsTests: XCTestCase {
    private var pasteboard: NSPasteboard!
    private var defaults: UserDefaults!
    private var suite = ""
    private var history: DatabaseQueue!
    private var speech: HeldTranscriber!
    private var compiler: HeldCompiler!
    private var generator: HeldGenerator!
    private var poster: HookedPoster!
    private var capture: AudioCapture!
    private var controller: DictationController!
    private var copied: [String] = []
    /// Copies marked as secret, which clipboard managers skip.
    private var marked: [String] = []
    private var held: CGEventFlags = []
    /// How often a paste has looked at the held keys: above zero, one is waiting for them.
    private var heldReads = 0
    private var secureInput = false
    private var shortCancels = 0
    private var trusted = true
    private var frontApp: pid_t = 1
    /// Runs once, the next time the app asks whether a password field has the keyboard.
    private var onNextSecureCheck: (() -> Void)?

    private let clip = "what the user had copied"

    override func setUp() async throws {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("vishprompt.tests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString(clip, forType: .string)
        suite = "vishprompt.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        history = try DatabaseQueue()
        try Database.migrator.migrate(history)
        speech = HeldTranscriber()
        compiler = HeldCompiler()
        generator = HeldGenerator()
        poster = HookedPoster(pasteboard: pasteboard)
        capture = AudioCapture()
        copied = []
        marked = []
        held = []
        heldReads = 0
        secureInput = false
        shortCancels = 0
        trusted = true
        frontApp = 1
        onNextSecureCheck = nil
        build(policy: PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3))
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        controller = nil
    }

    private func build(policy: PasteRestorePolicy, previewLifetime: TimeInterval = 90) {
        let consent = SmartPasteConsent(defaults: defaults)
        _ = consent.requestPermission(for: .subscription)
        let generator = generator!
        controller = DictationController(
            transcriber: speech,
            compiler: compiler,
            inserter: Inserter(
                policy: policy,
                pasteboard: pasteboard,
                poster: poster,
                isTrusted: { [weak self] in self?.trusted ?? true },
                isSecureInput: { [weak self] in
                    guard let self else { return false }
                    let hook = onNextSecureCheck
                    onNextSecureCheck = nil
                    hook?()
                    return secureInput
                },
                modifiersHeld: { [weak self] in
                    self?.heldReads += 1
                    return self?.held ?? []
                },
                frontApp: { [weak self] in self?.frontApp }
            ),
            settings: DestinationSettings(defaults: defaults),
            makePaster: { SmartPaster(provider: .subscription, generator: generator, consent: consent) },
            surroundings: .init(
                capture: capture,
                history: history,
                copyForUser: { [weak self] in
                    if $1 { self?.marked.append($0) } else { self?.copied.append($0) }
                },
                previewLifetime: previewLifetime,
                countShortCancel: { [weak self] in self?.shortCancels += 1 },
                showsOverlay: false,
                readClipboard: { [pasteboard] in ClipboardReader.read(from: pasteboard!) }
            )
        )
    }

    // MARK: Before the words are ready

    func testAKeyDownInTheLastFractionOfASecondKeepsTheNewRecording() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.finishCapture(modifiers: .shift)

        keyDown("Second")
        XCTAssertFalse(capture.isCapturing, "if the microphone fails now, the first one's words are used")
        capture.beginAccumulating()
        speak(0.9)
        await settle(0.3)

        XCTAssertTrue(capture.isCapturing, "the first dictation stopped the second one's recording")
        XCTAssertFalse(speech.received.contains { $0.contains(0.9) }, "the second one's audio was transcribed as the first's")
        let second = capture.stop()
        XCTAssertTrue(second.contains(0.9))
        XCTAssertFalse(second.contains(0.1), "the first one's last words are in the second")

        XCTAssertEqual(speech.received.count, 1, "the first one's words were thrown away")
        speech.release("the old words")
        try await firstIsKept("the old words")
    }

    /// The second before key-down is kept so a quick talker's first word is not cut off. It must
    /// not reach back into the dictation before.
    func testTheStartOfADictationNeverHoldsTheEndOfTheLastOne() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        XCTAssertTrue(capture.stop().contains(0.1))
        speak(0.5)

        keyDown("Second")
        capture.beginAccumulating()
        speak(0.9)
        let second = capture.stop()
        XCTAssertFalse(second.contains(0.1), "the first one's last words are in the second")
        XCTAssertTrue(second.contains(0.5), "the word begun just before the key went down was cut off")
        XCTAssertTrue(second.contains(0.9))
    }

    /// A double tap starts hands-free, and a quick talker is speaking before the second press.
    func testWordsSaidDuringADoubleTapAreKept() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.handle(.discardCapture(reason: .tooShort))

        keyDown("First")
        capture.beginAccumulating()
        speak(0.9)
        let samples = capture.stop()
        XCTAssertTrue(samples.contains(0.1), "the words said before the second press were cut off")
        XCTAssertTrue(samples.contains(0.9))
    }

    func testTheStartOfADictationNeverHoldsACancelledOne() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        capture.discard()

        keyDown("Second")
        capture.beginAccumulating()
        speak(0.9)
        XCTAssertFalse(capture.stop().contains(0.1))
    }

    func testWordsTranscribedTooLateAreNotInserted() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        try await startSecond()

        speech.release("the old words")
        await settle(0.2)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .transcribing)

        try await finishSecond()
        XCTAssertEqual(poster.pasted, ["the new words"])
        try await firstIsKept("the old words", of: 2)
        XCTAssertEqual(copied, [], "the clipboard changed with nothing on screen to say so")
    }

    /// The real speech model gives up when its task is cancelled.
    func testWordsStillBeingTranscribedAreKeptWhenTheNextOneStarts() async throws {
        speech.stopsWhenCancelled = true
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        keyDown("Second")
        speech.release("the old words")
        try await firstIsKept("the old words")
    }

    func testAKeyDownBeforeTranscribingEvenStartsKeepsTheWords() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        keyDown("Second")
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await firstIsKept("the old words")
    }

    /// "Paste again" in the menu takes the newest row.
    func testAnOldDictationSavedLateIsNotTheOnePastedAgain() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        await settle(0.01)
        try await startSecond()
        speech.releaseLatest("the new words")
        try await until("the second is in history") { try self.rows().count == 1 }
        await settle(0.01)
        speech.release("the old words")
        try await firstIsKept("the old words", of: 2)
        XCTAssertEqual(try Database.lastDictationText(in: history), "the new words")
    }

    func testAnEmptyOldDictationSaysNothingOverTheNewOne() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        try await startSecond()

        speech.release("")
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        try await until("the second is in history") { try !self.rows().isEmpty }
        XCTAssertEqual(try rows().map(\.app), ["Second"], "a dictation with no words was saved")
    }

    // MARK: While it is being rewritten

    func testARewriteThatFinishesTooLateIsNotInserted() async throws {
        compiler.sends = true
        try await firstIsBeingRewritten()
        try await startSecond()

        compiler.release("The old words, rewritten.")
        await settle(0.2)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        XCTAssertEqual(poster.pasted, ["the new words"])
        let first = try await firstIsKept("um so the first thing I would like to say is quite a bit longer than this", of: 2)
        XCTAssertEqual(first.compiledText, "The old words, rewritten.")
        XCTAssertEqual(first.provider, "subscription", "history says the words stayed on this Mac")
    }

    /// Cut off by the next one, as a real rewrite is.
    func testWordsWhoseRewriteWasCutOffAreKept() async throws {
        compiler.stopsWhenCancelled = true
        compiler.sends = true
        try await firstIsBeingRewritten()
        keyDown("Second")
        compiler.release("The old words, rewritten.")
        let said = "um so the first thing I would like to say is quite a bit longer than this"
        let first = try await firstIsKept(said)
        XCTAssertEqual(first.compiledText, said)
        XCTAssertEqual(first.provider, "subscription", "history says the words stayed on this Mac")
        XCTAssertEqual(first.requestJSON, "what was sent")
    }

    func testACardLeftWaitingIsKeptWhenTheNextOneStarts() async throws {
        try await firstIsOnItsCard()
        keyDown("Second")
        try await firstIsKept("the old words")
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, [])
    }

    /// R means "forget that, I'll say it again".
    func testACardStartedOverIsNotKept() async throws {
        try await firstIsOnItsCard()
        controller.handlePreview(.rerecord)
        keyDown("Second")
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0)
    }

    func testARewriteThatFinishesTooLateDoesNotOpenACard() async throws {
        try await firstIsBeingRewritten(source: .palmDouble)
        try await startSecond()

        compiler.release("The old words, rewritten.")
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        controller.handlePreview(.insert)
        await settle(0.2)
        XCTAssertEqual(poster.pasted, [], "Return inserted the first dictation during the second")
    }

    func testAnOldRewritesTextNeverShowsInTheNewOnesOverlay() async throws {
        try await firstIsBeingRewritten()
        keyDown("Second")
        controller.finish(samples: [2], modifiers: .none)
        try await until("the second is transcribing") { self.speech.waiting == 1 }
        speech.release("um so the second thing I would like to say is quite a bit longer than this")
        try await until("the second is being rewritten") { self.compiler.waiting == 2 }

        compiler.partial(0, "old words")
        await settle(0.1)
        guard case let .compiling(partial, _) = controller.hud else {
            return XCTFail("expected the second rewrite on screen, got \(controller.hud)")
        }
        XCTAssertEqual(partial, "")

        compiler.partial(1, "new words")
        try await until("the second one's own text shows") {
            if case .compiling("new words", _) = self.controller.hud { return true }
            return false
        }
        compiler.release("old")
        compiler.release("new")
    }

    // MARK: Smart Paste, edit and screenshot

    func testASmartPasteThatFinishesTooLateDoesNotOpenACard() async throws {
        try await firstIsASmartPaste()
        try await startSecond()
        generator.release(.success("the clip as a list"))
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        XCTAssertEqual(poster.pasted, ["the new words"])
        let first = try await firstIsKept("make this a list", of: 2)
        XCTAssertEqual(first.mode, DictationMode.smartPaste.rawValue)
        XCTAssertEqual(first.provider, "subscription", "history says the clip stayed on this Mac")
    }

    /// What was said is an instruction about the clip, not something to paste into an app.
    func testADroppedInstructionIsNeverPastedAgain() async throws {
        try await firstIsASmartPaste()
        keyDown("Second")
        generator.release(.success("the clip as a list"))
        try await firstIsKept("make this a list")
        XCTAssertNil(try Database.lastDictationText(in: history))
    }

    func testASmartPasteCardLeftWaitingNeverKeepsACopiedSecret() async throws {
        let secret = "sk-ant-api03-" + String(repeating: "Ab3dE", count: 12)
        keyDown("First")
        controller.use(clip: Task { .text("the key is \(secret)") })
        controller.finish(samples: [1], modifiers: .none)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("")
        try await until("its card is up") {
            if case .preview = self.controller.hud { return true }
            return false
        }
        keyDown("Second")
        let first = try await firstIsKept("")
        XCTAssertEqual(first.mode, DictationMode.smartPaste.rawValue)
        XCTAssertTrue(first.compiledText?.hasPrefix("the key is ") ?? false)
        XCTAssertFalse(first.compiledText?.contains(secret) ?? true, "a copied secret was saved")
    }

    func testASmartPasteThatFailsTooLateSaysNothing() async throws {
        try await firstIsASmartPaste()
        try await startSecond()
        generator.release(.failure(SmartPasteError.needsModel))
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
    }

    func testAnOldSmartPastesTextNeverShowsInTheNewOnesOverlay() async throws {
        try await firstIsASmartPaste()
        keyDown("Second")
        controller.finish(samples: [2], modifiers: .none)
        try await until("the second is transcribing") { self.speech.waiting == 1 }
        speech.release("um so the second thing I would like to say is quite a bit longer than this")
        try await until("the second is being rewritten") { self.compiler.waiting == 1 }

        generator.partial("old clip")
        await settle(0.1)
        guard case .compiling("", _) = controller.hud else {
            return XCTFail("expected an empty rewrite on screen, got \(controller.hud)")
        }
        generator.release(.success("old clip"))
        compiler.release("new")
    }

    func testAnOldEditWithNothingSelectedSaysNothing() async throws {
        let selection = Gate<SelectionContent>()
        keyDown("First")
        controller.use(selection: Task { await selection.value() })
        controller.finish(samples: [1], modifiers: .none)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("make this shorter")
        await settle(0.1)
        try await startSecond()

        selection.open(.none)
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        let first = try await firstIsKept("make this shorter", of: 2)
        XCTAssertEqual(first.mode, DictationMode.edit.rawValue)
    }

    func testAScreenshotPromptThatFinishesTooLateDoesNotOpenACard() async throws {
        keyDown("First", in: FocusContext(bundleIdentifier: "com.todesktop.230313mzl4w4u92"))
        let image = try blankImage()
        controller.use(clip: Task { .image(image) })
        controller.finish(samples: [1], modifiers: .none)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("please fix the button that is cut off at the bottom of this window")
        try await until("the screenshot prompt is being written", seconds: 30) { self.compiler.waiting == 1 }
        try await startSecond()

        compiler.release("Fix the button that is cut off at the bottom of this window.")
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        XCTAssertEqual(poster.pasted, ["the new words"])
        let first = try await firstIsKept("please fix the button that is cut off at the bottom of this window", of: 2)
        XCTAssertEqual(first.mode, DictationMode.screenshotFix.rawValue)
        XCTAssertEqual(first.compiledText ?? "", "", "what was asked about a screenshot could be pasted again")
    }

    // MARK: While it is being inserted

    func testAKeyDownJustBeforeThePasteStopsIt() async throws {
        held = .maskShift
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("the paste is waiting for ⇧") { self.heldReads > 0 }
        keyDown("Second")
        await settle(0.4)

        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
        try await firstIsKept("the old words")
    }

    /// The app reads the clipboard a moment after ⌘V. Putting the user's clip back the instant
    /// the next dictation starts would make it paste that instead.
    func testAKeyDownJustAfterThePasteLeavesTheWordsForTheAppToRead() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.5, quietPeriod: 0.3, maximumWait: 1))
        poster.afterPost = { [weak self] in self?.keyDown("Second") }
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("it is pasted") { !self.poster.pasted.isEmpty }
        await settle(0.1)
        XCTAssertEqual(pasteboard.string(forType: .string), "the old words")

        try await until("the user's clip is back") { self.pasteboard.string(forType: .string) == self.clip }
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.app, "First")
        XCTAssertEqual(try rows().first?.status, .inserted)
    }

    func testAnInsertAcceptedWithReturnFinishesWithoutTouchingTheNewOne() async throws {
        try await firstIsAcceptedWithReturn()
        try await startSecond()
        poster.gate.open(nil)
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(poster.pasted, ["the old words"], "Return was pressed, so it must still land")

        // "Inserted" used to show here, then close the overlay a second later.
        XCTAssertEqual(controller.hud, .transcribing)
        await settle(1.3)
        XCTAssertEqual(controller.hud, .transcribing)

        try await finishSecond()
        try await until("both are in history") { try self.rows().count == 2 }
        let saved = try rows()
        XCTAssertEqual(saved.first { $0.rawTranscript == "the old words" }?.app, "First")
        XCTAssertEqual(saved.first { $0.rawTranscript == "the old words" }?.startSource, StartSource.palmDouble.rawValue)
        XCTAssertEqual(saved.first { $0.rawTranscript == "the old words" }?.firstAction, "insert")
        XCTAssertEqual(saved.first { $0.rawTranscript == "the new words" }?.app, "Second")
        XCTAssertEqual(saved.first { $0.rawTranscript == "the new words" }?.startSource, StartSource.fnHold.rawValue)
    }

    /// Return was pressed and the paste is waiting for ⇧ to come up when the next one starts.
    func testReturnStillInsertsWhenTheNextOneStartsJustBeforeThePaste() async throws {
        held = .maskShift
        try await firstIsAcceptedWithReturn(waitForPaste: false)
        try await until("the paste is waiting for ⇧") { self.heldReads > 0 }
        XCTAssertEqual(poster.pasted, [])
        keyDown("Second")
        held = []
        try await until("the first is pasted") { self.poster.pasted == ["the old words"] }
        poster.gate.open(nil)
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.status, .inserted)
    }

    func testReturnThenAPasswordFieldKeepsTheWordsInHistory() async throws {
        secureInput = true
        try await firstIsAcceptedWithReturn(waitForPaste: false)
        try await startSecond()
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.app, "First")
        XCTAssertEqual(try rows().first?.status, .failed)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .transcribing)
    }

    func testAPasswordFieldOnItsOwnSavesNothing() async throws {
        secureInput = true
        try await firstIsAcceptedWithReturn(waitForPaste: false)
        try await until("the overlay says so") {
            if case .failed = self.controller.hud { return true }
            return false
        }
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
        XCTAssertEqual(poster.pasted, [])
    }

    /// Nobody accepted these words, so they are dropped as they were before history kept them.
    func testWordsDroppedBesideAPasswordFieldAreNotSaved() async throws {
        secureInput = true
        try await firstIsBeingRewritten()
        try await startSecond()
        secureInput = false
        compiler.release("The first thing.")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
        try await finishSecond()
        try await until("the second is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.app, "Second")
    }

    /// The field had the focus while they were said, and lost it before the next key-down.
    func testWordsSaidBesideAPasswordFieldThatWentAwayAreNotSaved() async throws {
        secureInput = true
        try await firstIsBeingRewritten()
        secureInput = false
        keyDown("Second")
        compiler.release("The first thing.")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
    }

    /// The same, when the next key-down comes before the last fraction of a second has arrived.
    func testLastWordsBesideAPasswordFieldThatWentAwayAreNotSaved() async throws {
        secureInput = true
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.finishCapture(modifiers: .shift)
        secureInput = false
        keyDown("Second")
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
    }

    func testAPasteRefusedByAPasswordFieldAsTheNextOneStartsIsNotSaved() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        secureInput = true
        var startedSecond = false
        onNextSecureCheck = { [weak self] in
            startedSecond = true
            self?.keyDown("Second")
        }
        speech.release("the old words")
        try await until("the second has started") { startedSecond }
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words nobody accepted beside a password field were saved")
        XCTAssertEqual(poster.pasted, [])
    }

    func testACardLeftBesideAPasswordFieldIsNotSaved() async throws {
        try await firstIsOnItsCard()
        secureInput = true
        keyDown("Second")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "a card beside a password field was saved")
    }

    func testAnInsertThatFailsLateHandsTheWordsBackWithoutTouchingTheNewOne() async throws {
        try await firstIsAcceptedWithReturn()
        try await startSecond()
        poster.gate.open(InsertionError.eventCreationFailed)
        try await until("the words are handed back") { !self.copied.isEmpty }
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        try await until("both are in history") { try self.rows().count == 2 }
    }

    func testAnUnexpectedInsertErrorLateSaysNothingOverTheNewOne() async throws {
        try await firstIsAcceptedWithReturn()
        try await startSecond()
        poster.gate.open(CocoaError(.featureUnsupported))
        await settle(0.2)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        try await firstIsKept("the old words", of: 2, as: .failed)
    }

    /// The second paste must not take the first one's words for the user's clip.
    func testTwoPastesCloseTogetherStillGiveTheUserTheirClipBack() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.3, quietPeriod: 0.2, maximumWait: 1))
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("the first is pasted") { self.poster.pasted.count == 1 }
        try await startSecond()
        speech.release("the new words")
        try await until("the second is pasted") { self.poster.pasted.count == 2 }
        await settle(0.6)
        XCTAssertEqual(poster.pasted, ["the old words", "the new words"])
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
    }

    /// fn+V right after a dictation means what the user copied, not the words being pasted.
    func testAPasteStartedWhileTheLastOneLandsReadsTheUsersClip() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.3, quietPeriod: 0.2, maximumWait: 1))
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("the first is pasted") { self.poster.pasted.count == 1 }
        keyDown("Second")
        XCTAssertEqual(pasteboard.string(forType: .string), "the old words")
        guard case let .text(text) = await controller.usersClip() else { return XCTFail("no text") }
        XCTAssertTrue("\(text)".contains(clip), "\(text)")
    }

    // MARK: Cancelled

    func testAnOldCancelledRecordingIsKeptInHistoryOnly() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        try await startSecond()
        speech.release("the old words")
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.app, "First")
        XCTAssertEqual(try rows().first?.status, .cancelled)
        XCTAssertEqual(copied, [], "the clipboard changed with nothing on screen to say so")
        XCTAssertEqual(controller.hud, .transcribing)
        await settle(0.9)
        XCTAssertEqual(controller.hud, .transcribing)
        try await finishSecond()
        try await until("both are in history") { try self.rows().count == 2 }
    }

    /// The real speech model gives up when its task is cancelled.
    func testALongCancelledRecordingSurvivesTheNextOneStarting() async throws {
        speech.stopsWhenCancelled = true
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        keyDown("Second")
        speech.release("the old words")
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.status, .cancelled)
        XCTAssertEqual(copied, [])
    }

    // MARK: "Copy" in the menu

    func testCopyCopiesTheLastDictation() async throws {
        try save("the last words")
        controller.copyLastDictation()
        XCTAssertEqual(copied, ["the last words"])
    }

    func testCopyWithNoDictationsSaysSo() {
        controller.copyLastDictation()
        XCTAssertEqual(copied, [])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.nothingToCopy))
    }

    func testCopySaysSoWhenHistoryCannotBeRead() async throws {
        try await history.write { try $0.execute(sql: "DROP TABLE dictation") }
        controller.copyLastDictation()
        XCTAssertEqual(copied, [])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.historyUnreadableForCopy))
    }

    func testCopyWithNoDictationsLeavesTheOneInProgressAlone() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("it is transcribing") { self.speech.waiting == 1 }
        controller.copyLastDictation()
        XCTAssertEqual(controller.hud, .transcribing)
        XCTAssertEqual(copied, [])
    }

    // MARK: "Paste again" in the menu

    func testPasteAgainPastesTheLastDictation() async throws {
        try save("the last words")
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, ["the last words"])
        XCTAssertEqual(controller.hud, .hidden)
        XCTAssertEqual(copied, [])
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
    }

    func testPasteAgainWithoutPermissionSaysSoAndCopies() async throws {
        try save("the last words")
        trusted = false
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, ["the last words"])
        XCTAssertEqual(controller.hud, .failed(message: "VishPrompt can't paste without Accessibility permission. Grant it in Setup. Copied: press ⌘V where you want it."))
    }

    func testPasteAgainAfterAnotherAppCameForwardSaysSoAndCopies() async throws {
        try save("the last words")
        frontApp = 2
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, ["the last words"])
        XCTAssertEqual(controller.hud, .failed(message: "Another app came to the front first. Copied: press ⌘V where you want it."))
    }

    /// The paste leaves the words on the clipboard itself, marked so clipboard managers skip them.
    /// A second, plain copy would undo that.
    func testPasteAgainIntoAPasswordFieldSaysSoWithoutAPlainCopy() async throws {
        try save("the last words")
        secureInput = true
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, [])
        XCTAssertEqual(pasteboard.string(forType: .string), "the last words")
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.sentence(InsertionError.secureInputActive.localizedDescription)))
    }

    func testPasteAgainWithNoDictationsSaysSo() async throws {
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, [])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.nothingToPasteAgain))
    }

    func testPasteAgainSaysSoWhenHistoryCannotBeRead() async throws {
        try await history.write { try $0.execute(sql: "DROP TABLE dictation") }
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.historyUnreadable))
    }

    /// The overlay is the dictation's, and so is the clipboard: nothing would say it had changed.
    func testAFailedPasteAgainLeavesADictationInProgressAlone() async throws {
        try save("the last words")
        try await firstIsOnItsCard()
        let card = controller.hud
        trusted = false
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(controller.hud, card)
        XCTAssertEqual(copied, [])
        trusted = true
        controller.handlePreview(.insert)
        try await until("the card's words are pasted") { self.poster.pasted == ["the old words"] }
    }

    /// Refusing a password field normally leaves the words on the clipboard. With a card up, nothing
    /// could say the user's own copy had been replaced.
    func testPasteAgainBesideAPasswordFieldLeavesTheClipboardToADictationInProgress() async throws {
        try save("the last words")
        try await firstIsOnItsCard()
        let card = controller.hud
        secureInput = true
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(controller.hud, card)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
    }

    /// The capsule would otherwise name the app of the last dictation.
    func testAFailedPasteAgainNamesNoOtherApp() async throws {
        try save("the last words")
        controller.use(clip: Task { .text("one two three") })
        XCTAssertEqual(controller.hudContext.mode, .paste)
        trusted = false
        await controller.pasteAgain(into: 1)
        XCTAssertNil(controller.hudContext.app)
        XCTAssertEqual(controller.hudContext.mode, .dictate)
    }

    // MARK: Pause dictation

    /// Pausing hides the card, so it has to stop waiting for an answer too.
    func testPausingWithACardUpCancelsIt() async throws {
        try await firstIsOnItsCard()
        controller.stop()
        try await until("the overlay is free") { self.controller.hud == .hidden }
        try await until("the card is in history") { try self.rows().map(\.status) == [.cancelled] }
        XCTAssertNil(try rows().first?.firstAction, "a key nobody pressed was counted")
        trusted = false
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(copied, ["the old words"])
        guard case .failed = controller.hud else { return XCTFail("nothing said why: \(controller.hud)") }
    }

    /// A password field hides the keyboard from the app, so Escape can't get here, but Pause can.
    func testPausingBesideAPasswordFieldSavesNoCard() async throws {
        try await firstIsOnItsCard()
        secureInput = true
        controller.stop()
        try await until("the overlay is free") { self.controller.hud == .hidden }
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "a card beside a password field was saved")
        XCTAssertEqual(copied, [])
    }

    func testALongRecordingEndedBesideAPasswordFieldIsNotKept() async throws {
        longRecording()
        secureInput = true
        controller.handle(.discardCapture(reason: .escape))
        await settle(0.2)
        XCTAssertEqual(speech.received.count, 0, "words said beside a password field were transcribed")
        speech.release("the old words")
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
        XCTAssertEqual(copied, [])
    }

    func testALongRecordingEndedElsewhereIsKept() async throws {
        longRecording()
        controller.handle(.discardCapture(reason: .escape))
        capture.shutdown()
        try await until("it is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, ["the old words"])
    }

    // MARK: Words a password field was beside

    /// The field had the keyboard while the words were said, and was gone by the end.
    func testAPasswordFieldThatCameAndWentDuringARecordingKeepsNothing() async throws {
        longRecording()
        secureInput = true
        controller.meterTick()
        secureInput = false
        controller.handle(.discardCapture(reason: .escape))
        await settle(0.2)
        XCTAssertEqual(speech.received.count, 0, "words said beside a password field were transcribed")
        speech.release("the old words")
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
        XCTAssertEqual(copied + marked, [])
    }

    func testAPasswordFieldAtKeyDownKeepsNothing() async throws {
        secureInput = true
        longRecording()
        secureInput = false
        controller.handle(.discardCapture(reason: .escape))
        await settle(0.2)
        XCTAssertEqual(speech.received.count, 0, "words said beside a password field were transcribed")
        speech.release("the old words")
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
        XCTAssertEqual(copied + marked, [])
    }

    /// The same recording, finished normally and dropped by the next one.
    func testWordsDroppedAfterAPasswordFieldCameAndWentAreNotSaved() async throws {
        keyDown("First")
        secureInput = true
        controller.meterTick()
        secureInput = false
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        keyDown("Second")
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
    }

    /// Those words may still be asked for: inserted elsewhere, they are saved like any other.
    func testWordsInsertedAfterAPasswordFieldWentAwayAreSaved() async throws {
        keyDown("First")
        secureInput = true
        controller.meterTick()
        secureInput = false
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("the first is in history") { try self.rows().count == 1 }
        XCTAssertEqual(try rows().first?.status, .inserted)
        XCTAssertEqual(poster.pasted, ["the old words"])
    }

    func testACancelledRecordingIsNotKeptWhenAPasswordFieldAppears() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        secureInput = true
        speech.release("the old words")
        try await until("the overlay says so") { self.controller.hud == .cancelled }
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words were saved beside a password field")
        XCTAssertEqual(copied + marked, [])
    }

    func testACancelledRecordingDroppedBesideAPasswordFieldIsNotKept() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        secureInput = true
        keyDown("Second")
        secureInput = false
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words dropped beside a password field were saved")
        XCTAssertEqual(copied + marked, [])
    }

    /// A field that has the keyboard during the next one says nothing about these words.
    func testACancelledRecordingIsKeptWhenTheFieldBelongsToTheNextOne() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        keyDown("Second")
        secureInput = true
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied + marked, [])
    }

    func testACardThatTimesOutBesideAPasswordFieldIsCopiedMarked() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3), previewLifetime: 0.4)
        try await firstIsOnItsCard()
        secureInput = true
        try await until("the card gives up") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["the old words"])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.previewExpired(isPaste: false)))
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0)
    }

    func testACardThatTimesOutElsewhereIsCopiedPlainly() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3), previewLifetime: 0.4)
        try await firstIsOnItsCard()
        try await until("the card gives up") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(marked, [])
    }

    /// Escape reaches the app once the field is gone, but the words were still said beside it.
    func testEscapeOnACardOfWordsSaidBesideAPasswordFieldSavesNothing() async throws {
        secureInput = true
        try await firstIsOnItsCard()
        secureInput = false
        controller.handlePreview(.cancel)
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words said beside a password field were saved")
    }

    func testEscapeOnACardElsewhereSavesIt() async throws {
        try await firstIsOnItsCard()
        controller.handlePreview(.cancel)
        try await firstIsKept("the old words")
    }

    func testAFailedRewriteBesideAPasswordFieldIsCopiedMarked() async throws {
        compiler.fails = true
        try await firstIsBeingRewritten()
        secureInput = true
        compiler.release("")
        try await until("the words are handed back") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["um so the first thing I would like to say is quite a bit longer than this"])
        XCTAssertEqual(try rows().count, 0)
    }

    func testAFailedRewriteElsewhereIsCopiedPlainly() async throws {
        compiler.fails = true
        try await firstIsBeingRewritten()
        compiler.release("")
        try await until("the words are handed back") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, ["um so the first thing I would like to say is quite a bit longer than this"])
        XCTAssertEqual(marked, [])
    }

    /// The keystroke failed, and by then a password field had the keyboard.
    func testAFailedPasteBesideAPasswordFieldIsCopiedMarkedAndNotSaved() async throws {
        try await firstIsAcceptedWithReturn()
        secureInput = true
        poster.gate.open(InsertionError.eventCreationFailed)
        try await until("the words are handed back") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["the old words"])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words handed back beside a password field were saved too")
    }

    /// Nothing on screen says they were handed back, so accepted words are saved as well.
    func testAFailedPasteBesideAPasswordFieldDuringTheNextOneIsSaved() async throws {
        try await firstIsAcceptedWithReturn()
        try await startSecond()
        secureInput = true
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied, [])
        XCTAssertEqual(marked, ["the old words"])
    }

    /// The user went to another app, and the field with the keyboard there takes passwords.
    func testMovingToAPasswordFieldInAnotherAppIsCopiedMarkedAndNotSaved() async throws {
        let shaped = FocusContext(bundleIdentifier: "com.example.not-in-front")
        keyDown("First", in: shaped)
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        secureInput = true
        speech.release("the old words")
        try await until("the words are handed back") { !(self.copied + self.marked).isEmpty }
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["the old words"])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words handed back beside a password field were saved too")
        XCTAssertEqual(poster.pasted, [])
    }

    func testMovingToAnotherAppCopiesPlainlyAndSaves() async throws {
        let shaped = FocusContext(bundleIdentifier: "com.example.not-in-front")
        keyDown("First", in: shaped)
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(marked, [])
    }

    /// An accepted Smart Paste is not copied, because the clipboard still holds the user's clip. So
    /// history is the only place it can go, whatever was in front while the words were said.
    func testAnAcceptedSmartPasteThatFindsAnotherAppIsSavedAfterAPasswordField() async throws {
        try await firstIsASmartPaste(in: FocusContext(bundleIdentifier: "com.example.not-in-front"), afterPasswordField: true)
        try await firstsSmartPasteIsAcceptedAndKept(as: .cancelled)
    }

    func testAnAcceptedSmartPasteThatFailsIsSavedAfterAPasswordField() async throws {
        try await firstIsASmartPaste(afterPasswordField: true)
        trusted = false
        try await firstsSmartPasteIsAcceptedAndKept(as: .failed)
    }

    private func firstsSmartPasteIsAcceptedAndKept(as status: DictationRecord.Status) async throws {
        XCTAssertTrue(controller.current.wasBesidePasswordField, "the field was not seen, so this proves nothing")
        generator.release(.success("the clip as a list"))
        try await until("its card is up") {
            if case .preview = self.controller.hud { return true }
            return false
        }
        controller.handlePreview(.insert)
        let first = try await firstIsKept("make this a list", as: status)
        XCTAssertEqual(first.compiledText, "the clip as a list")
        XCTAssertEqual(copied + marked, [], "the user's clip was replaced")
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
        XCTAssertEqual(poster.pasted, [])
    }

    /// A paste waits for held keys to come up, and a password field can take the keyboard meanwhile.
    func testAPasswordFieldThatAppearsWhileThePasteWaitsGetsNothing() async throws {
        held = .maskShift
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("the paste is waiting") { self.heldReads > 0 }
        secureInput = true
        held = []
        try await until("the overlay says so") {
            if case .failed = self.controller.hud { return true }
            if case .inserted = self.controller.hud { return true }
            return false
        }
        XCTAssertEqual(poster.pasted, [], "the words went into a password field")
        XCTAssertEqual(pasteboard.string(forType: .string), "the old words")
        XCTAssertTrue(pasteboard.types?.contains(ClipboardReader.concealedType) ?? false)
        XCTAssertEqual(copied, [])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words refused by a password field were saved")
    }

    func testPasteAgainAfterMovingToAPasswordFieldIsCopiedMarked() async throws {
        try save("the last words")
        frontApp = 2
        secureInput = true
        await controller.pasteAgain(into: 1)
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["the last words"])
    }

    /// Nothing may be typed, and no card may come up, once the app is paused. The words are kept.
    func testPausingInTheLastFractionOfASecondKeepsTheWords() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.finishCapture(modifiers: .shift)
        controller.stop()
        try await until("the overlay is free") { self.controller.hud == .hidden }
        try await until("it is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    func testPausingWhileTranscribingInsertsNothing() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        try await until("the overlay is free") { self.controller.hud == .hidden }
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    func testPausingWhileRewritingPutsUpNoCard() async throws {
        try await firstIsBeingRewritten(source: .palmDouble)
        controller.stop()
        try await until("the overlay is free") { self.controller.hud == .hidden }
        compiler.release("The first thing.")
        try await firstIsKept("um so the first thing I would like to say is quite a bit longer than this")
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    /// Return was pressed before the pause, so these words were asked for.
    func testPausingWhilePastingFinishesThePaste() async throws {
        try await firstIsAcceptedWithReturn()
        controller.stop()
        poster.gate.open(nil)
        try await until("it is in history") { try self.rows().map(\.status) == [.inserted] }
        await settle(0.2)
        XCTAssertEqual(try rows().count, 1, "saved twice")
        XCTAssertEqual(poster.pasted, ["the old words"])
        XCTAssertEqual(controller.hud, .hidden)
    }

    /// The clipboard has just been replaced, and paused or not the user has to be told.
    func testAPasteThatFailsAfterPausingSaysSo() async throws {
        try await firstIsAcceptedWithReturn()
        controller.stop()
        XCTAssertEqual(controller.hud, .hidden, "a message that comes now would be dropped")
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.insertFailed(
            InsertionError.eventCreationFailed.localizedDescription, isPaste: false
        )))
    }

    /// Pausing from the app's own window puts that window in front, so the words have nowhere to go.
    func testPausingFromAnotherWindowSaysTheWordsWereCopied() async throws {
        try await firstIsOnItsCard(in: FocusContext(bundleIdentifier: "com.example.not-in-front"))
        controller.handlePreview(.insert)
        controller.stop()
        try await firstIsKept("the old words")
        XCTAssertEqual(poster.pasted, [])
        XCTAssertEqual(copied, ["the old words"])
        guard case let .failed(message) = controller.hud else { return XCTFail("nothing said the clipboard was replaced") }
        XCTAssertTrue(message.contains("isn't in front any more"), message)
    }

    /// Copied and said to be, so there is no reason to save what may be private.
    func testAPasteRefusedByAPasswordFieldAfterPausingSaysSoAndSavesNothing() async throws {
        try await firstIsOnItsCard()
        secureInput = true
        controller.handlePreview(.insert)
        controller.stop()
        try await until("the overlay says so") {
            if case .failed = self.controller.hud { return true }
            return false
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "the old words")
        XCTAssertTrue(pasteboard.types?.contains(ClipboardReader.concealedType) ?? false)
        XCTAssertEqual(poster.pasted, [])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words refused by a password field were saved")
    }

    func testAFailedPasteBesideAPasswordFieldAfterPausingIsCopiedMarkedAndNotSaved() async throws {
        try await firstIsAcceptedWithReturn()
        controller.stop()
        secureInput = true
        poster.gate.open(InsertionError.eventCreationFailed)
        try await until("the overlay says so") {
            if case .failed = self.controller.hud { return true }
            return false
        }
        XCTAssertEqual(copied, [])
        XCTAssertEqual(marked, ["the old words"])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words handed back beside a password field were saved too")
    }

    func testPausingFromAnotherWindowBesideAPasswordFieldSavesNothing() async throws {
        try await firstIsOnItsCard(in: FocusContext(bundleIdentifier: "com.example.not-in-front"))
        controller.handlePreview(.insert)
        controller.stop()
        secureInput = true
        try await until("the overlay says so") {
            if case .failed = self.controller.hud { return true }
            return false
        }
        XCTAssertEqual(copied, [], "a clipboard manager would keep these words")
        XCTAssertEqual(marked, ["the old words"])
        await settle(0.2)
        XCTAssertEqual(try rows().count, 0, "words handed back beside a password field were saved too")
    }

    func testPausingWhileTranscribingSavesNothingWhenAPasswordFieldAppears() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        secureInput = true
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words were saved beside a password field")
        XCTAssertEqual(copied + marked, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    func testPausingWhileRewritingSavesNothingWhenAPasswordFieldAppears() async throws {
        try await firstIsBeingRewritten()
        controller.stop()
        secureInput = true
        compiler.release("The first thing.")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words were saved beside a password field")
        XCTAssertEqual(copied + marked, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    /// The last fraction of a second is transcribed only after pausing.
    func testPausingInTheLastFractionOfASecondSavesNothingWhenAPasswordFieldAppears() async throws {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.finishCapture(modifiers: .shift)
        controller.stop()
        try await until("it is transcribing") { self.speech.waiting == 1 }
        secureInput = true
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words were saved beside a password field")
        XCTAssertEqual(copied + marked, [])
    }

    /// Paused, and then another began: a field that has the keyboard now is beside that one.
    func testWordsLeftByPausingAreKeptWhenTheFieldBelongsToTheNextOne() async throws {
        keyDown("First")
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        keyDown("Second")
        secureInput = true
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied + marked, [])
    }

    func testAPasteThatFailsLateLeavesTheNewOnesMessageUp() async throws {
        try await firstIsAcceptedWithReturn()
        try await startSecond()
        speech.release("")
        try await until("the second says it heard nothing") { self.controller.hud != .transcribing }
        let message = controller.hud
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(controller.hud, message)
    }

    /// "Cancelled" is about the newer one, which is over. That the clipboard changed matters more.
    func testAPasteThatFailsWhileTheNextOneSaysCancelledSaysSo() async throws {
        try await firstIsAcceptedWithReturn()
        keyDown("Second")
        capture.beginAccumulating()
        speak(0.1)
        controller.handle(.discardCapture(reason: .escape))
        XCTAssertEqual(controller.hud, .cancelled)
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied, ["the old words"])
        let message = HUDState.failed(message: HUDCopy.insertFailed(
            InsertionError.eventCreationFailed.localizedDescription, isPaste: false
        ))
        XCTAssertEqual(controller.hud, message)
        await settle(0.9)
        XCTAssertEqual(controller.hud, message, "hidden when \"Cancelled\" would have been")
    }

    // MARK: An older paste that fails under a newer one's words

    func testAPasteThatFailsLateLeavesTheNewOnesWordsOnTheClipboard() async throws {
        try await firstIsAcceptedWithReturn()
        try await secondIsKeptAndCopied()
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", of: 2, as: .failed)
        XCTAssertEqual(copied + marked, ["the new words"], "the overlay says the new words are copied")
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.cancelledKept))
    }

    /// Without history the clipboard is the only place left for the older words.
    func testAPasteThatFailsLateIsCopiedWhenThereIsNoHistory() async throws {
        history = nil
        build(policy: PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3))
        try await firstIsAcceptedWithReturn()
        try await secondIsKeptAndCopied()
        poster.gate.open(InsertionError.eventCreationFailed)
        try await until("the old words are copied") { self.copied == ["the new words", "the old words"] }
        XCTAssertEqual(marked, [])
    }

    /// Beside a password field accepted words are saved only if the clipboard does not have them.
    func testAnAcceptedPasteBesideAPasswordFieldThatIsNotCopiedIsSaved() async throws {
        secureInput = true
        try await firstIsOnItsCard()
        secureInput = false
        poster.holdsNext = true
        controller.handlePreview(.insert)
        try await until("it is pasting") { self.poster.pasted.count == 1 }
        try await secondIsKeptAndCopied()
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", of: 2, as: .failed)
        XCTAssertEqual(copied + marked, ["the new words"])
    }

    func testAPasteThatFindsAnotherAppLateLeavesTheNewOnesWordsOnTheClipboard() async throws {
        let shaped = FocusContext(bundleIdentifier: "com.example.not-in-front")
        try await whileTheClipboardIsBusy {
            try await self.firstIsOnItsCard(in: shaped)
            self.controller.handlePreview(.insert)
            try await self.secondIsKeptAndCopied()
        }
        try await firstIsKept("the old words", of: 2)
        XCTAssertEqual(copied + marked, ["the new words"])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.cancelledKept))
        XCTAssertEqual(poster.pasted, [])
    }

    func testAPasteRefusedLateByAPasswordFieldLeavesTheNewOnesWordsOnTheClipboard() async throws {
        try await whileTheClipboardIsBusy {
            try await self.firstIsOnItsCard()
            self.controller.handlePreview(.insert)
            try await self.secondIsKeptAndCopied()
            self.secureInput = true
        }
        try await firstIsKept("the old words", of: 2, as: .failed)
        XCTAssertEqual(copied + marked, ["the new words"])
        XCTAssertEqual(pasteboard.string(forType: .string), clip, "the refused words went on the clipboard")
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.cancelledKept))
        XCTAssertEqual(poster.pasted, [])
    }

    /// Here the clipboard is the only place the new words are.
    func testAPasteThatFailsLateLeavesTheWordsOfARewriteThatFailed() async throws {
        try await firstIsAcceptedWithReturn()
        let said = "um so the second thing I would like to say is quite a bit longer than this"
        compiler.fails = true
        keyDown("Second")
        controller.finish(samples: [2], modifiers: .none)
        try await until("the second is transcribing") { self.speech.waiting == 1 }
        speech.release(said)
        try await until("the second is being rewritten") { self.compiler.waiting == 1 }
        compiler.release("")
        try await until("the second is handed back") { self.copied == [said] }
        let message = controller.hud
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied + marked, [said])
        XCTAssertEqual(controller.hud, message)
    }

    func testAPasteThatFailsLateLeavesTheWordsOfACardThatTimedOut() async throws {
        build(policy: PasteRestorePolicy(receiptTimeout: 0.05, quietPeriod: 0.01, maximumWait: 0.3), previewLifetime: 2)
        try await firstIsAcceptedWithReturn()
        keyDown("Second", source: .palmDouble)
        controller.finish(samples: [2], modifiers: .shift)
        try await until("the second is transcribing") { self.speech.waiting == 1 }
        speech.release("the new words")
        try await until("its card gives up") { self.copied == ["the new words"] }
        let message = HUDState.failed(message: HUDCopy.previewExpired(isPaste: false))
        XCTAssertEqual(controller.hud, message)
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied + marked, ["the new words"])
        XCTAssertEqual(controller.hud, message)
    }

    /// The message about the new words has been replaced by one that says nothing of them.
    func testAPasteThatFailsLateIsCopiedOnceTheMessageAboutTheNewWordsIsGone() async throws {
        try await firstIsAcceptedWithReturn()
        try await secondIsKeptAndCopied()
        try await until("the second is in history") { try self.rows().count == 1 }
        try await history.write { _ = try DictationRecord.deleteAll($0) }
        controller.copyLastDictation()
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.nothingToCopy))
        poster.gate.open(InsertionError.eventCreationFailed)
        try await firstIsKept("the old words", as: .failed)
        XCTAssertEqual(copied, ["the new words", "the old words"])
    }

    func testASmartPasteThatFailsAfterPausingSaysTheClipIsStillThere() async throws {
        try await firstIsASmartPaste()
        generator.release(.success("the clip as a list"))
        try await until("its card is up") {
            if case .preview = self.controller.hud { return true }
            return false
        }
        trusted = false
        controller.handlePreview(.insert)
        controller.stop()
        try await firstIsKept("make this a list", as: .failed)
        XCTAssertEqual(copied + marked, [], "the user's clip was replaced")
        XCTAssertEqual(pasteboard.string(forType: .string), clip)
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.insertFailed(
            InsertionError.notTrusted.localizedDescription, isPaste: true
        )))
    }

    /// Left recording, the first press after resuming would end a dictation nobody is making.
    func testPausingEndsAHandsFreeRecording() {
        let actions = Mutex<[HotkeyAction]>([])
        let monitor = HotkeyMonitor { action in actions.withLock { $0.append(action) } }
        monitor.reportChassisTap()
        XCTAssertTrue(monitor.isRecording)
        monitor.stop()
        XCTAssertFalse(monitor.isRecording)
        XCTAssertEqual(actions.withLock { $0.last }, .discardCapture(reason: .paused), "Home counts Escapes, and this is not one")
    }

    func testPausingAShortRecordingIsNotCountedAsACancel() {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.handle(.discardCapture(reason: .paused))
        XCTAssertEqual(shortCancels, 0)
        XCTAssertFalse(capture.isCapturing)
        XCTAssertEqual(controller.hud, .cancelled)
    }

    func testEscapeOnAShortRecordingIsCounted() {
        keyDown("First")
        capture.beginAccumulating()
        speak(0.1)
        controller.handle(.discardCapture(reason: .escape))
        XCTAssertEqual(shortCancels, 1)
        XCTAssertEqual(controller.hud, .cancelled)
    }

    func testPausingALongRecordingKeepsIt() async throws {
        longRecording()
        controller.handle(.discardCapture(reason: .paused))
        capture.shutdown()
        try await until("it is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(shortCancels, 0)
    }

    func testPausingWhileACancelledRecordingIsTranscribedSaysItWasKept() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        XCTAssertEqual(controller.hud, .hidden)
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.cancelledKept))
    }

    /// Pause, Resume, Pause, all before the words are ready.
    func testPausingTwiceStillSaysACancelledRecordingWasKept() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        controller.stop()
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, ["the old words"])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.cancelledKept))
    }

    func testACancelledRecordingIsNotKeptWhenAPasswordFieldAppearsAfterPausing() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        secureInput = true
        speech.release("the old words")
        await settle(0.3)
        XCTAssertEqual(try rows().count, 0, "words were saved beside a password field")
        XCTAssertEqual(copied + marked, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    /// The clipboard belongs to the newer one, even once it has left the screen.
    func testACancelledRecordingLeftByPausingStaysOffTheClipboardOnceAnotherHasRun() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        try await startSecond()
        speech.releaseLatest("the new words")
        try await until("the second has come and gone") { try self.rows().count == 1 && self.controller.hud == .hidden }
        speech.release("the old words")
        try await firstIsKept("the old words", of: 2)
        XCTAssertEqual(copied, [])
        XCTAssertEqual(controller.hud, .hidden)
    }

    /// Nothing is copied unless the overlay can say so.
    func testACancelledRecordingLeftByPausingLeavesAnotherMessageUp() async throws {
        keyDown("First")
        controller.keepCancelled([1])
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        controller.stop()
        controller.copyLastDictation()
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.nothingToCopy))
        speech.release("the old words")
        try await firstIsKept("the old words")
        XCTAssertEqual(copied, [])
        XCTAssertEqual(controller.hud, .failed(message: HUDCopy.nothingToCopy))
    }

    func testPausingWithNothingInProgressSaysNothing() {
        let actions = Mutex<[HotkeyAction]>([])
        HotkeyMonitor { action in actions.withLock { $0.append(action) } }.stop()
        XCTAssertEqual(actions.withLock { $0 }, [])
        controller.stop()
        XCTAssertEqual(controller.hud, .hidden)
    }

    // MARK: One at a time, for contrast

    func testADictationOnItsOwnIsInsertedAndSaved() async throws {
        keyDown("Second")
        controller.finish(samples: [2], modifiers: .shift)
        try await until("it is transcribing") { self.speech.waiting == 1 }
        try await finishSecond()
        XCTAssertEqual(poster.pasted, ["the new words"])
        try await until("it is in history") { try self.rows().count == 1 }
    }

    // MARK: Steps

    private func keyDown(_ app: String, source: StartSource = .fnHold, in context: FocusContext = .unknown) {
        controller.startTurn(source: source, in: context, app: app)
    }

    /// Leaves the second dictation transcribing, behind anything already waiting.
    private func startSecond() async throws {
        let before = speech.waiting
        keyDown("Second")
        controller.finish(samples: [2], modifiers: .shift)
        try await until("the second is transcribing") { self.speech.waiting == before + 1 }
        XCTAssertEqual(controller.hud, .transcribing)
    }

    private func finishSecond() async throws {
        speech.release("the new words")
        try await until("the second is inserted") {
            if case .inserted = self.controller.hud { return true }
            return false
        }
    }

    /// A long recording ended with Escape: in History, on the clipboard, and the overlay says so.
    private func secondIsKeptAndCopied() async throws {
        keyDown("Second")
        controller.keepCancelled([2])
        try await until("the second is transcribing") { self.speech.waiting == 1 }
        speech.release("the new words")
        try await until("the overlay says it is copied") {
            self.controller.hud == .failed(message: HUDCopy.cancelledKept)
        }
        XCTAssertEqual(copied + marked, ["the new words"])
    }

    /// Something else is using the clipboard, so a paste accepted meanwhile waits until `steps` are done.
    private func whileTheClipboardIsBusy(_ steps: () async throws -> Void) async throws {
        let busy = Gate<Bool>()
        let other = Task { await ClipboardTurns.shared.take { await busy.value() } }
        defer { busy.open(true) }
        try await until("the clipboard is busy") { busy.isWaiting }
        try await steps()
        busy.open(true)
        _ = await other.value
    }

    /// Hands-free for longer than the length a cancelled recording is kept from.
    private func longRecording() {
        keyDown("First")
        controller.current.startedAt = Date(timeIntervalSinceNow: -HUDCopy.keepCancelledAfter - 1)
        capture.beginAccumulating()
        speak(0.1)
    }

    private func firstIsBeingRewritten(source: StartSource = .fnHold) async throws {
        keyDown("First", source: source)
        controller.finish(samples: [1], modifiers: .none)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("um so the first thing I would like to say is quite a bit longer than this")
        try await until("the first is being rewritten") { self.compiler.waiting == 1 }
    }

    private func firstIsASmartPaste(in context: FocusContext = .unknown, afterPasswordField: Bool = false) async throws {
        secureInput = afterPasswordField
        keyDown("First", in: context)
        secureInput = false
        controller.use(clip: Task { .text("one two three") })
        controller.finish(samples: [1], modifiers: .none)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("make this a list")
        try await until("the clip is being rewritten") { self.generator.isWaiting }
    }

    /// The first is in history once, with nothing saved twice.
    @discardableResult
    private func firstIsKept(_ said: String, of count: Int = 1, as status: DictationRecord.Status = .cancelled) async throws -> DictationRecord {
        try await until("the first is in history") { try self.rows().contains { $0.app == "First" } }
        try await until("\(count) in history") { try self.rows().count == count }
        await settle(0.2)
        XCTAssertEqual(try rows().count, count, "saved twice")
        let first = try XCTUnwrap(rows().first { $0.app == "First" })
        XCTAssertEqual(first.rawTranscript, said)
        XCTAssertEqual(first.status, status)
        XCTAssertNil(first.insertedLevel)
        return first
    }

    private func firstIsAcceptedWithReturn(waitForPaste: Bool = true) async throws {
        poster.holdsNext = true
        try await firstIsOnItsCard()
        controller.handlePreview(.insert)
        guard waitForPaste else { return }
        try await until("it is pasting") { self.poster.pasted.count == 1 }
    }

    private func firstIsOnItsCard(in context: FocusContext = .unknown) async throws {
        keyDown("First", source: .palmDouble, in: context)
        controller.finish(samples: [1], modifiers: .shift)
        try await until("the first is transcribing") { self.speech.waiting == 1 }
        speech.release("the old words")
        try await until("its card is up") {
            if case .preview = self.controller.hud { return true }
            return false
        }
    }

    // MARK: Helpers

    private func save(_ words: String) throws {
        let row = DictationController.historyRow(
            id: UUID().uuidString, said: words, compiled: CompiledPrompt(text: words, level: .verbatim),
            destination: DestinationResolver.resolve(.unknown), status: .inserted, sent: nil
        )
        try history.write { try row.insert($0) }
    }

    private func rows() throws -> [DictationRecord] {
        try history.read { try DictationRecord.fetchAll($0) }
    }

    private func speak(_ value: Float) {
        [Float](repeating: value, count: 1600).withUnsafeBufferPointer {
            capture.accept($0, seconds: 0.1, peak: value, bufferEnd: nil)
        }
    }

    private func blankImage() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func settle(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private struct TimedOut: Error { let what: String }

    private func until(_ what: String, seconds: Double = 5, _ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if try condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(what: what)
    }
}

// MARK: - Fakes that wait to be told, and ignore cancellation

/// Hands out one value once. Opening before or after anyone waits both work.
private final class Gate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var opened: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    var isWaiting: Bool { lock.withLock { waiter != nil } }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = lock.withLock {
                if let opened { return opened }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func open(_ value: Value) {
        let waiting = lock.withLock {
            opened = value
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: value)
    }
}

/// Answers calls in the order they came in.
private final class HeldTranscriber: Transcriber, @unchecked Sendable {
    let id = "held"
    let displayName = "Held"
    private let lock = NSLock()
    private var gates: [Gate<String>] = []
    private var calls: [[Float]] = []
    var stopsWhenCancelled = false

    var waiting: Int { lock.withLock { gates.filter(\.isWaiting).count } }
    var received: [[Float]] { lock.withLock { calls } }

    func prepare(progress: (@Sendable (Double) -> Void)?) async throws {}
    func isReady() async -> Bool { true }

    func transcribe(samples: [Float], hints: TranscriptionHints) async throws -> Transcript {
        let gate = Gate<String>()
        lock.withLock {
            gates.append(gate)
            calls.append(samples)
        }
        let words = await gate.value()
        if stopsWhenCancelled { try Task.checkCancellation() }
        return Transcript(text: words, confidence: 1, audioDuration: 1, processingTime: 0.01)
    }

    func release(_ words: String) {
        lock.withLock { gates.isEmpty ? nil : gates.removeFirst() }?.open(words)
    }

    func releaseLatest(_ words: String) {
        lock.withLock { gates.popLast() }?.open(words)
    }
}

private func noteSent() throws {
    try SendLog.current?.note(.init(choice: .init(provider: .subscription, escalated: false), requestJSON: "what was sent"))
}

private final class HeldCompiler: PromptCompiling, @unchecked Sendable {
    private struct Call {
        let gate = Gate<String>()
        let onPartial: @Sendable (String) -> Void
    }
    private let lock = NSLock()
    private var calls: [Call] = []
    var stopsWhenCancelled = false
    /// Notes the words as sent to Claude, as the real one does.
    var sends = false
    var fails = false

    var waiting: Int { lock.withLock { calls.filter(\.gate.isWaiting).count } }

    func compile(_ request: CompileRequest, onPartial: @escaping @Sendable (String) -> Void) async throws -> CompiledPrompt {
        let call = Call(onPartial: onPartial)
        if sends { try noteSent() }
        lock.withLock { calls.append(call) }
        let text = await call.gate.value()
        if stopsWhenCancelled { try Task.checkCancellation() }
        if fails { throw URLError(.notConnectedToInternet) }
        return CompiledPrompt(text: text, level: request.level)
    }

    func partial(_ index: Int, _ text: String) {
        lock.withLock { calls[index] }.onPartial(text)
    }

    func release(_ text: String) {
        lock.withLock { calls.isEmpty ? nil : calls.removeFirst() }?.gate.open(text)
    }
}

private final class HeldGenerator: TextGenerating, @unchecked Sendable {
    private let gate = Gate<Result<String, any Error>>()
    private let lock = NSLock()
    private var onDelta: (@Sendable (String) -> Void)?

    var isWaiting: Bool { gate.isWaiting }

    func generate(_ request: GenerationRequest, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
        lock.withLock { self.onDelta = onDelta }
        try noteSent()
        return try await gate.value().get()
    }

    func partial(_ text: String) { lock.withLock { onDelta }?(text) }
    func release(_ result: Result<String, any Error>) { gate.open(result) }
}

/// Notes what was on the clipboard when ⌘V was sent, which is what the app would paste.
@MainActor
private final class HookedPoster: KeyEventPosting {
    let gate = Gate<(any Error)?>()
    var holdsNext = false
    var afterPost: (() -> Void)?
    private(set) var pasted: [String] = []
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }

    func postChord(key: CGKeyCode, flags: CGEventFlags) async throws {
        pasted.append(pasteboard.string(forType: .string) ?? "")
        let hook = afterPost
        afterPost = nil
        hook?()
        guard holdsNext else { return }
        holdsNext = false
        if let error = await gate.value() { throw error }
    }
}
