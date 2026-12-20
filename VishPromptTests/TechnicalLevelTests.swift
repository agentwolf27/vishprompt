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
        XCTAssertFalse(DictationController.needsPreview(destinationRequires: false, startedByTap: false),
                       "every other level behaves as before")
    }

    func testOnThisMacThePreviewSaysItIsOnlyACleanup() {
        XCTAssertNotNil(HUDCopy.technicalNote(attempted: .technical, provider: .local))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .subscription))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .technical, provider: .apiKey))
        XCTAssertNil(HUDCopy.technicalNote(attempted: .full, provider: .local))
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
