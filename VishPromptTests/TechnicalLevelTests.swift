import XCTest
@testable import VishPrompt

/// The Technical level: "technical mode …" at the start of a dictation names what the speaker
/// described in an engineer's terms. It is the one level allowed to replace the speaker's words,
/// so it is asked for by voice only, always previews, and keeps the guardrail on invented
/// identifiers.
final class TechnicalLevelTests: XCTestCase {
    // MARK: The spoken phrase

    func testEachPhraseAsksForTechnicalAndIsStripped() {
        for phrase in ["technical mode", "make it technical", "translate to technical"] {
            let decision = LevelHeuristic.decide(transcript: "\(phrase), swarm do whatever you wanna do", destination: .claudeCode)
            XCTAssertEqual(decision.level, .technical, phrase)
            XCTAssertEqual(decision.transcript, "swarm do whatever you wanna do", phrase)
        }
    }

    func testAShortUtteranceStillGetsTechnicalWhenAskedFor() {
        // Under 25 words is normally LIGHT; the phrase wins, as "prompt mode" already does.
        let decision = LevelHeuristic.decide(transcript: "technical mode fix the jumpy header", destination: .message)
        XCTAssertEqual(decision.level, .technical)
    }

    func testThePhraseMidSentenceIsContent() {
        let decision = LevelHeuristic.decide(transcript: "can we switch the docs to technical mode later", destination: .message)
        XCTAssertNotEqual(decision.level, .technical)
        XCTAssertEqual(decision.transcript, "can we switch the docs to technical mode later")
    }

    func testABarePhraseIsContent() {
        XCTAssertNil(LevelHeuristic.spokenCommand(in: "technical mode"))
        XCTAssertNil(LevelHeuristic.spokenCommand(in: "technical modes are confusing"))
    }

    func testNothingButThePhraseChoosesTechnical() {
        let long = Array(repeating: "the header jumps around when the page loads", count: 10).joined(separator: " ")
        for destination in Destination.all {
            XCTAssertNotEqual(LevelHeuristic.decide(transcript: long, destination: destination).level, .technical, destination.id)
        }
    }

    // MARK: Never picked for the speaker

    func testTechnicalIsOffTheTabCycleAndTheNumberKeys() {
        XCTAssertEqual(EditLevel.cycle, [.verbatim, .light, .medium, .full])
        XCTAssertFalse(EditLevel.cycle.contains(.technical), "Settings' level picker lists the cycle")
        XCTAssertEqual(EditLevel.full.cycled, .verbatim, "Tab from Compiled wraps as before")
        XCTAssertEqual(EditLevel.technical.cycled, .verbatim)
        XCTAssertEqual(PreviewLevels.previous(before: .technical), .full)
        XCTAssertEqual(PreviewLevels.previous(before: .verbatim), .full, "⇧Tab never lands on Technical")
        XCTAssertNil(PreviewLevels.level(forNumber: 5))
    }

    func testNoDestinationDefaultsToTechnical() {
        for destination in Destination.all {
            XCTAssertNotEqual(destination.defaultLevel, .technical, destination.id)
        }
    }

    // MARK: Routing and the request

    func testItGoesWhereCompiledGoesOnTheStrongerModel() {
        XCTAssertEqual(ModelChoice.forLevel(.technical), .sonnet)
        XCTAssertEqual(EditLevel.technical.lowered, .full, "a guardrail rejection steps down to Compiled")
        XCTAssertGreaterThan(EditLevel.technical, .full)
        let policy = ProviderPolicy(fastPath: .local, compilePath: .subscription)
        XCTAssertEqual(policy.provider(for: .technical), .subscription)
    }

    func testTheRequestAsksForTechnicalAndThePromptDefinesIt() {
        let user = SystemPrompt.userMessage(for: CompileRequest(transcript: "the top bar jumps", level: .technical, destination: "claude_code"))
        XCTAssertTrue(user.contains("<edit_level>TECHNICAL</edit_level>"))
        let core = SystemPrompt.core
        XCTAssertTrue(core.contains("- TECHNICAL:"))
        XCTAssertTrue(core.contains("Never add a cause, diagnosis"), "naming is allowed, diagnosing is not")
        XCTAssertTrue(core.contains("keep the speaker's wording for that part"), "vague stays vague")
        XCTAssertTrue(core.contains("no other level does"), "rule 4's exception is limited to this level")
    }

    // MARK: Guardrails still hold

    func testAPlainTechnicalTermPasses() async throws {
        let model = RecordingGenerator { _ in "Why does my list page have an N+1 query problem?" }
        let result = try await Compiler(generator: model).compile(CompileRequest(
            transcript: "why is my page doing like a hundred database calls one for every row in the list",
            level: .technical,
            destination: "chat"
        ))
        XCTAssertEqual(result.level, .technical)
        XCTAssertEqual(result.text, "Why does my list page have an N+1 query problem?")
        XCTAssertEqual(model.requests.first?.model, .sonnet)
    }

    func testAnInventedIdentifierIsStillRejectedAndStepsDownToCompiled() async throws {
        let model = RecordingGenerator { request in
            request.user.contains("<edit_level>TECHNICAL</edit_level>")
                ? "Fix the layout shift caused by the useEffect in src/Header.tsx."
                : "Stop the top bar jumping around while the page loads."
        }
        let result = try await Compiler(generator: model).compile(CompileRequest(
            transcript: "the top bar jumps around while the page loads make it stop",
            level: .technical,
            destination: "claude_code"
        ))
        XCTAssertEqual(model.requests.count, 2)
        XCTAssertTrue(model.requests[1].user.contains("<edit_level>FULL</edit_level>"))
        XCTAssertEqual(result.level, .full)
        XCTAssertFalse(result.text.contains("useEffect"))
        XCTAssertNotNil(result.guardrailReason)
    }

    // MARK: Seen before it lands

    func testATechnicalRewriteAlwaysPreviews() {
        XCTAssertTrue(DictationController.needsPreview(destinationRequires: false, startedByTap: false, technical: true),
                      "Slack or a browser, which insert straight away otherwise")
        XCTAssertFalse(DictationController.needsPreview(destinationRequires: false, startedByTap: false, technical: false),
                       "every other level behaves as before")
    }

    func testOnThisMacThePreviewSaysItIsOnlyACleanup() {
        let done = CompiledPrompt(text: "x", level: .technical)
        XCTAssertNotNil(HUDCopy.technicalNote(attempted: .technical, provider: .local, level: done.level, usedRawFallback: done.usedRawFallback))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .subscription, level: done.level, usedRawFallback: done.usedRawFallback))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .apiKey, level: done.level, usedRawFallback: done.usedRawFallback))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .full, provider: .local, level: .full, usedRawFallback: false))
    }

    /// What the app does, as opposed to the one-generator compiler above: the rejected rewrite
    /// is redone as a cleanup on this Mac, with no second model call, and the preview says so.
    func testInTheAppARejectedRewriteBecomesALocalCleanupAndThePreviewSaysSo() async throws {
        let model = RecordingGenerator { _ in "Fix the layout shift caused by the useEffect in src/Header.tsx." }
        var compiler = Compiler(generator: model)
        compiler.localRetry = LocalGenerator()
        let result = try await compiler.compile(CompileRequest(
            transcript: "um the top bar jumps around while the page loads make it stop",
            level: .technical,
            destination: "claude_code"
        ))
        XCTAssertEqual(model.requests.count, 1, "no second model call")
        XCTAssertEqual(result.level, .light)
        XCTAssertFalse(result.usedRawFallback)
        XCTAssertFalse(result.text.contains("useEffect"))
        XCTAssertTrue(result.text.lowercased().contains("the top bar jumps around"))

        let note = try XCTUnwrap(HUDCopy.technicalNote(attempted: .technical, provider: .subscription, level: result.level, usedRawFallback: result.usedRawFallback))
        XCTAssertTrue(note.contains("failed a check"))
        XCTAssertTrue(note.contains("only cleaned up"))
    }

    func testARejectedRewriteWithASelfCorrectionNamesTheLevelThatStoodIn() throws {
        // `LocalCleanup.needsModel` sends these to a second model call at FULL.
        let full = CompiledPrompt(text: "x", level: .full, guardrailReason: "rejected")
        let note = try XCTUnwrap(HUDCopy.technicalNote(attempted: .technical, provider: .apiKey, level: full.level, usedRawFallback: full.usedRawFallback))
        XCTAssertTrue(note.contains(EditLevel.full.displayName))
        // The raw fallback has its own line, "this is exactly what you said": never both.
        let raw = CompiledPrompt(text: "x", level: .verbatim, usedRawFallback: true)
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .apiKey, level: raw.level, usedRawFallback: raw.usedRawFallback))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .local, level: raw.level, usedRawFallback: raw.usedRawFallback))
    }

    // MARK: Tab after a spoken command

    func testTheLevelKeysRewriteWithoutTheSpokenPhrase() {
        for phrase in ["technical mode", "prompt mode"] {
            let said = "\(phrase), the top bar jumps around"
            for level in [EditLevel.light, .medium, .full] {
                XCTAssertEqual(LevelHeuristic.source(for: level, transcript: said), "the top bar jumps around",
                               "\(phrase) must not reach the model as content")
            }
            XCTAssertEqual(LevelHeuristic.source(for: .verbatim, transcript: said), said, "key 1 gives back every word")
        }
        let plain = "can we switch the docs to technical mode later"
        XCTAssertEqual(LevelHeuristic.source(for: .full, transcript: plain), plain)
        XCTAssertEqual(LevelHeuristic.source(for: .full, transcript: "technical mode"), "technical mode", "a bare phrase is content")
        XCTAssertEqual(LevelHeuristic.source(for: .full, transcript: ""), "")
    }

    /// Speech recognition capitalises and punctuates, so the phrase rarely arrives in lower case.
    func testThePhraseIsHeardTheWayTheRecogniserWritesIt() {
        for said in ["Technical mode. Fix the header.", "TECHNICAL MODE: Fix the header.", "  Technical mode, Fix the header."] {
            let decision = LevelHeuristic.decide(transcript: said, destination: .chat)
            XCTAssertEqual(decision.level, .technical, said)
            XCTAssertEqual(decision.transcript, "Fix the header.", said)
        }
        XCTAssertNil(LevelHeuristic.spokenCommand(in: "Technical mode..."), "nothing after it to rewrite")
    }

    func testHoldingControlBeatsTheSpokenPhrase() {
        let decision = LevelHeuristic.decide(transcript: "technical mode, fix it", destination: .claudeCode, override: .full)
        XCTAssertEqual(decision.level, .full)
        XCTAssertEqual(decision.transcript, "fix it")
    }

    /// Shift inserts straight into most apps, so a dropped word would never be seen.
    func testHoldingShiftKeepsEveryWordIncludingThePhrase() {
        for said in ["Make it technical but friendly", "technical mode, fix it", "prompt mode is the name of the setting"] {
            let decision = LevelHeuristic.decide(transcript: " \(said) ", destination: .message, override: .verbatim)
            XCTAssertEqual(decision.level, .verbatim)
            XCTAssertEqual(decision.transcript, said)
        }
    }

    // MARK: With a screenshot

    private func fix(_ reply: String, said: String = "the top bar jumps around while the page loads") async throws -> ScreenshotPromptResult {
        var compiler = Compiler(generator: RecordingGenerator { _ in reply })
        compiler.localRetry = LocalGenerator()
        return try await ScreenshotPrompter(compiler: compiler).build(
            ask: said, screenshot: ScreenshotText(text: "Error: boom", lineCount: 1),
            destination: .claudeCode, level: .technical, vocabulary: [])
    }

    func testAScreenshotPromptSaysWhenTheTechnicalRewriteWasRejected() async throws {
        let rejected = try await fix("Fix the layout shift caused by the useEffect in src/Header.tsx.")
        XCTAssertEqual(rejected.level, .light)
        for without in [false, true] {
            let notes = HUDCopy.fixNotes(rejected, showingWithout: without, attempted: .technical, provider: .subscription)
            XCTAssertTrue(notes.contains { $0.contains("failed a check") }, "after Tab too: \(notes)")
        }
        let good = try await fix("Stop the layout shift in the header during page load.")
        XCTAssertEqual(good.level, .technical)
        XCTAssertEqual(HUDCopy.fixNotes(good, showingWithout: false, attempted: .technical, provider: .subscription), [HUDCopy.readLines(good.lineCount)])
        XCTAssertTrue(HUDCopy.fixNotes(good, showingWithout: false, attempted: .technical, provider: .local).contains { $0.contains("only cleaned up") })
    }

    /// Every rewrite is rejected and nothing cleans up on this Mac: the ask is the words as spoken.
    func testAScreenshotPromptCarriesTheRawFallback() async throws {
        let said = "the top bar jumps around while the page loads"
        let compiler = Compiler(generator: RecordingGenerator { _ in "Fix the useEffect in src/Header.tsx." })
        let result = try await ScreenshotPrompter(compiler: compiler).build(
            ask: said, screenshot: ScreenshotText(text: "Error: boom", lineCount: 1),
            destination: .claudeCode, level: .technical, vocabulary: [])
        XCTAssertTrue(result.usedRawFallback)
        XCTAssertEqual(result.withoutScreenshot, said)
        XCTAssertEqual(HUDCopy.fixNotes(result, showingWithout: false, attempted: .technical, provider: .apiKey),
                       [HUDCopy.readLines(result.lineCount), HUDCopy.rawFallback])
    }

    func testAScreenshotPromptWithNothingSaidOrARawFallbackDoesNotClaimATechnicalRewrite() {
        var result = ScreenshotPromptResult(text: "x", withoutScreenshot: "", level: .verbatim, lineCount: 2)
        XCTAssertEqual(HUDCopy.fixNotes(result, showingWithout: false, attempted: .technical, provider: nil), [HUDCopy.readLines(2)])
        result.usedRawFallback = true
        XCTAssertEqual(HUDCopy.fixNotes(result, showingWithout: false, attempted: .technical, provider: .apiKey),
                       [HUDCopy.readLines(2), HUDCopy.rawFallback])
    }

    /// Every rewrite was rejected, so no request is kept, but the words still went out: the card
    /// and history must not say they stayed on this Mac.
    @MainActor
    func testARejectedScreenshotRewriteStillSaysItsWordsWereSent() async throws {
        let said = "the top bar jumps around while the page loads"
        let compiler = Compiler(generator: RecordingGenerator { _ in "Fix the useEffect in src/Header.tsx." })
        let result = try await ScreenshotPrompter(compiler: compiler).build(
            ask: said, screenshot: ScreenshotText(text: "Error: boom", lineCount: 1),
            destination: .claudeCode, level: .technical, vocabulary: [])
        XCTAssertNil(result.requestJSON)
        for without in [false, true] {
            let fix = DictationController.FixPreview(result: result, showingWithout: without, heard: "technical mode, " + said, attempted: .technical,
                                                     choice: DictationController.fixChoice(asked: said, level: .technical, policy: ProviderPolicy()))
            XCTAssertEqual(fix.choice?.provider, .subscription)
            let compiled = DictationController.compiledFix(fix)
            XCTAssertEqual(compiled.sentTo, .subscription)
            XCTAssertTrue(compiled.usedRawFallback, "history calls it a raw fallback, not a plain insert")
        }
    }

    @MainActor
    func testAScreenshotPromptWithNothingToSendSaysItStayedOnThisMac() {
        let result = ScreenshotPromptResult(text: "x", withoutScreenshot: "", level: .verbatim, lineCount: 2)
        for (heard, asked, level) in [("", "", EditLevel.full), ("technical mode", "", .technical), ("technical mode", " \n", .technical),
                                      ("fix this", "fix this", .verbatim)] {
            let choice = DictationController.fixChoice(asked: asked, level: level, policy: ProviderPolicy())
            XCTAssertNil(choice, "\(heard) at \(level)")
            let fix = DictationController.FixPreview(result: result, showingWithout: false, heard: heard, attempted: level, choice: choice)
            XCTAssertNil(DictationController.compiledFix(fix).sentTo)
        }
    }

    /// The card is drawn from what was decided before sending, not from Settings, which may have
    /// changed since. Settings hold one answer at a time, so a card that read them would get at
    /// least one of these wrong whatever they say.
    @MainActor
    func testTheCardSaysWhereTheWordsWentWhateverSettingsSayNow() {
        let base = CompiledPrompt(text: "x", level: .full)
        let cases: [(RoutingGenerator.Choice?, ProviderChoice?, String)] = [
            (.init(provider: .subscription, escalated: false), .subscription, HUDCopy.source(for: .subscription)),
            (.init(provider: .apiKey, escalated: true), .apiKey, HUDCopy.source(for: .apiKey, escalated: true)),
            (.init(provider: .local, escalated: false), nil, "Stayed on this Mac."),
            (nil, nil, "Stayed on this Mac."),
        ]
        for (choice, sentTo, line) in cases {
            let compiled = base.routed(by: choice)
            XCTAssertEqual(compiled.sentTo, sentTo)
            let card = DictationController.dictationPreview(compiled, destination: .claudeCode, attempted: .full, sent: nil)
            XCTAssertEqual(card.source, line)
        }
    }

    /// Cancelling words that every rewrite was rejected for is still a cancel.
    @MainActor
    func testARawFallbackIsOnlyCalledInsertedWhenItWasInserted() {
        XCTAssertEqual(DictationController.historyStatus(.inserted, usedRawFallback: true), .rawFallback)
        for status in [DictationRecord.Status.cancelled, .failed] {
            XCTAssertEqual(DictationController.historyStatus(status, usedRawFallback: true), status)
        }
        XCTAssertEqual(DictationController.historyStatus(.inserted, usedRawFallback: false), .inserted)
    }

    func testAShellPromptStillObeysTheSpokenPhraseButPreviews() {
        let decision = LevelHeuristic.decide(transcript: "technical mode, list the files", destination: .shell)
        XCTAssertEqual(decision.level, .technical)
        XCTAssertTrue(DictationController.needsPreview(destinationRequires: Destination.shell.requiresPreview,
                                                       startedByTap: false, technical: true))
    }

    func testAVeryLongTechnicalRequestIsStillCheckedForLengthAndInvention() async throws {
        let said = Array(repeating: "the list jumps when a row loads", count: 400).joined(separator: " ")
        let model = RecordingGenerator { _ in Array(repeating: "layout shift", count: 4000).joined(separator: " ") }
        var compiler = Compiler(generator: model)
        compiler.localRetry = LocalGenerator()
        let result = try await compiler.compile(CompileRequest(transcript: said, level: .technical, destination: "claude_code"))
        XCTAssertNotEqual(result.level, .technical)
        XCTAssertNotNil(result.guardrailReason)
    }

    @MainActor
    func testCancellingATechnicalRewriteIsACancellationNotAFailure() async {
        struct Cancelled: TextGenerating {
            func generate(_ request: GenerationRequest, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
                onDelta("Fix the lay")
                throw CancellationError()
            }
        }
        do {
            _ = try await Compiler(generator: Cancelled()).compile(CompileRequest(
                transcript: "the top bar jumps around", level: .technical, destination: "claude_code"))
            XCTFail("a cancelled rewrite must not return text")
        } catch {
            XCTAssertTrue(DictationController.isCancellation(error))
        }
    }

    // MARK: Golden cases

    func testTheGoldenSetHasTechnicalCasesIncludingOneThatMustNotTranslate() throws {
        let directory = try XCTUnwrap(Bundle(for: Self.self).resourceURL).appending(path: "Fixtures/golden", directoryHint: .isDirectory)
        let technical = try GoldenCase.loadAll(from: directory).filter { $0.level == .technical }
        XCTAssertGreaterThanOrEqual(technical.count, 4)
        let vague = try XCTUnwrap(technical.first { $0.id == "technical-too-vague" })
        XCTAssertTrue(vague.expected.lowercased().contains("settings page"), "the speaker's words survive")
        XCTAssertTrue(vague.mustContain.isEmpty)
    }
}
