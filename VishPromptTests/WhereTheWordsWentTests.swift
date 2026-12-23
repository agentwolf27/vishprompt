import GRDB
import XCTest
@testable import VishPrompt

/// Once a dictation's words have gone to Claude for any of its versions, neither the card nor
/// the history may say they stayed on this Mac. These run the real compiler and the real routing
/// with fake models, and read history back from a database in memory.
@MainActor
final class WhereTheWordsWentTests: XCTestCase {
    private let said = "please fix the login bug on the settings page"
    private let rewritten = "Please fix the login bug on the settings page."

    /// Settings that a test can change while a rewrite is running.
    private final class FakeSettings: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ProviderPolicy
        init(_ value: ProviderPolicy) { self.value = value }
        var policy: ProviderPolicy {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private struct Failing: TextGenerating {
        let error: GenerationError
        func generate(_: GenerationRequest, onDelta: @escaping @Sendable (String) -> Void) async throws -> String { throw error }
    }

    /// Has received the words, and answers only by being cancelled.
    private struct NeverAnswers: TextGenerating {
        let received: XCTestExpectation
        func generate(_: GenerationRequest, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
            received.fulfill()
            try await Task.sleep(for: .seconds(60))
            return ""
        }
    }

    private func compiler(
        _ settings: FakeSettings,
        claude: any TextGenerating,
        local: any TextGenerating = LocalGenerator()
    ) -> Compiler {
        Compiler(policySource: { settings.policy }, route: { policy, level in
            RoutingGenerator(policy: policy, level: level, local: local, subscription: claude, api: claude)
        })
    }

    private func rewrite(_ text: String, at level: EditLevel, with compiler: Compiler, in sends: SendLog) async throws -> CompiledPrompt {
        try await SendLog(partOf: sends).track {
            try await compiler.compile(CompileRequest(transcript: text, level: level, destination: "message"))
        }
    }

    private func card(_ compiled: CompiledPrompt, _ sends: SendLog) -> String {
        DictationController.dictationPreview(compiled, destination: .message, attempted: compiled.level, sent: sends.last).source
    }

    /// The row as History shows it after the app has been reopened.
    private func reopened(_ compiled: CompiledPrompt, _ sends: SendLog, status: DictationRecord.Status = .inserted) throws -> DictationRecord {
        let row = DictationController.historyRow(
            id: "row", said: said, compiled: compiled, destination: .message, status: status, sent: sends.close()
        )
        let queue = try Database.makeQueue(path: nil)
        try queue.write { try row.insert($0) }
        return try XCTUnwrap(try HistoryStore.recent(in: queue).first).record
    }

    private func assertSent(_ row: DictationRecord, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(row.provider, "subscription", file: file, line: line)
        XCTAssertEqual(HistoryFormat.sentLine(row), "Sent to your Claude subscription", file: file, line: line)
        XCTAssertFalse(HistoryFormat.rowLine(row).contains("stayed"), file: file, line: line)
        XCTAssertTrue(HistoryFormat.sentMessage(row)?.contains("login bug") ?? false, "the exact message must be there", file: file, line: line)
    }

    // MARK: Switching versions

    func testAVersionMadeHereDoesNotHideThatAnotherOneWasSent() async throws {
        let claude = RecordingGenerator { [rewritten] _ in rewritten }
        let fake = compiler(FakeSettings(.default), claude: claude)
        let sends = SendLog()
        let first = try await rewrite(said, at: .medium, with: fake, in: sends)
        XCTAssertEqual(claude.requests.count, 1)
        XCTAssertEqual(card(first, sends), HUDCopy.source(for: .subscription))

        let cleaned = try await rewrite(said, at: .light, with: fake, in: sends)
        XCTAssertEqual(claude.requests.count, 1, "light cleanup runs on this Mac")
        XCTAssertNil(cleaned.sentTo, "this version was made here")
        for version in [cleaned, CompiledPrompt(text: said, level: .verbatim)] {
            XCTAssertEqual(card(version, sends), "Sent your words to your Claude subscription for another version.")
            let row = try reopened(version, sends)
            assertSent(row)
            XCTAssertEqual(row.compiledText, version.text)
            XCTAssertEqual(row.requestJSON, first.requestJSON)
        }
    }

    func testAVersionMadeHereFirstStopsSayingSoOnceAnotherIsSent() async throws {
        let fake = compiler(FakeSettings(.default), claude: RecordingGenerator { [rewritten] _ in rewritten })
        let sends = SendLog()
        let light = try await rewrite(said, at: .light, with: fake, in: sends)
        XCTAssertEqual(card(light, sends), "Stayed on this Mac.")
        _ = try await rewrite(said, at: .medium, with: fake, in: sends)
        XCTAssertNotEqual(card(light, sends), "Stayed on this Mac.", "back to the saved version")
        assertSent(try reopened(light, sends))
    }

    func testWordsThatNeverLeftStillSayTheyStayed() async throws {
        let claude = RecordingGenerator()
        let fake = compiler(FakeSettings(.offline), claude: claude)
        let sends = SendLog()
        let compiled = try await rewrite(said, at: .medium, with: fake, in: sends)
        XCTAssertEqual(claude.requests.count, 0)
        XCTAssertEqual(card(compiled, sends), "Stayed on this Mac.")
        let row = try reopened(compiled, sends)
        XCTAssertEqual(HistoryFormat.sentLine(row), "Stayed on this Mac")
        XCTAssertNil(HistoryFormat.sentMessage(row))
    }

    // MARK: Settings changed partway

    func testChangingSettingsWhileARewriteRunsChangesNothing() async throws {
        let settings = FakeSettings(.default)
        let fake = compiler(settings, claude: RecordingGenerator { [rewritten] _ in
            settings.policy = .offline
            return rewritten
        })
        let sends = SendLog()
        let compiled = try await rewrite(said, at: .medium, with: fake, in: sends)
        XCTAssertEqual(settings.policy, .offline)
        XCTAssertEqual(card(compiled, sends), HUDCopy.source(for: .subscription))
        assertSent(try reopened(compiled, sends))
    }

    func testAVersionMadeAfterSwitchingToThisMacStillRemembersTheFirst() async throws {
        let settings = FakeSettings(.default)
        let fake = compiler(settings, claude: RecordingGenerator { [rewritten] _ in rewritten })
        let sends = SendLog()
        _ = try await rewrite(said, at: .medium, with: fake, in: sends)
        settings.policy = .offline
        let second = try await rewrite(said, at: .full, with: fake, in: sends)
        XCTAssertNil(second.sentTo)
        XCTAssertFalse(card(second, sends).contains("Stayed"))
        assertSent(try reopened(second, sends))
    }

    /// Settings changed after the overlay said "on this Mac" but before the request was made.
    func testASecondRoundThatGoesToClaudeCounts() async throws {
        let settings = FakeSettings(.offline)
        let claude = RecordingGenerator { _ in "please fix the login bug on Friday, I mean on Monday" }
        // This Mac's answer is rejected, and by the next round Settings say Claude.
        let local = RecordingGenerator { _ in
            settings.policy = ProviderPolicy(fastPath: .subscription, compilePath: .subscription)
            return "Sure! Here is something else about 4711 unrelated things."
        }
        var fake = compiler(settings, claude: claude, local: local)
        fake.localRetry = nil
        let sends = SendLog()
        let compiled = try await rewrite("please fix the login bug on Friday, I mean on Monday", at: .medium, with: fake, in: sends)
        XCTAssertGreaterThan(claude.requests.count, 0, "the second round went to Claude")
        XCTAssertFalse(card(compiled, sends).contains("Stayed"))
        assertSent(try reopened(compiled, sends))
    }

    // MARK: Failed or cancelled after sending

    func testARewriteThatFailsAfterSendingStillCounts() async throws {
        for error in [GenerationError.http(status: 529, message: "overloaded"), .emptyResponse, .transport("lost the connection")] {
            let fake = compiler(FakeSettings(.default), claude: Failing(error: error))
            let sends = SendLog()
            let light = try await rewrite(said, at: .light, with: fake, in: sends)
            do {
                _ = try await rewrite(said, at: .medium, with: fake, in: sends)
                XCTFail("expected \(error)")
            } catch {}
            XCTAssertFalse(card(light, sends).contains("Stayed"), "\(error)")
            assertSent(try reopened(light, sends))
        }
    }

    func testARewriteThatCouldNotBeSentDoesNotCount() async throws {
        for error in [GenerationError.missingAPIKey, .commandNotFound] {
            let fake = compiler(FakeSettings(.default), claude: Failing(error: error))
            let sends = SendLog()
            let light = try await rewrite(said, at: .light, with: fake, in: sends)
            _ = try? await rewrite(said, at: .medium, with: fake, in: sends)
            XCTAssertEqual(card(light, sends), "Stayed on this Mac.", "\(error)")
            XCTAssertEqual(HistoryFormat.sentLine(try reopened(light, sends)), "Stayed on this Mac")
        }
    }

    func testPressingAKeyWhileARewriteIsOutStillCounts() async throws {
        let received = expectation(description: "Claude has the words")
        let fake = compiler(FakeSettings(.default), claude: NeverAnswers(received: received))
        let sends = SendLog()
        let light = try await rewrite(said, at: .light, with: fake, in: sends)
        let running = Task { try await rewrite(said, at: .medium, with: fake, in: sends) }
        await fulfillment(of: [received], timeout: 5)
        // Esc now, before the rewrite has ended in any way.
        XCTAssertFalse(card(light, sends).contains("Stayed"))
        assertSent(try reopened(light, sends, status: .cancelled))
        running.cancel()
        do { _ = try await running.value; XCTFail("expected a cancellation") } catch {
            XCTAssertTrue(DictationController.isCancellation(error))
        }
        XCTAssertNotNil(sends.last, "a cancelled rewrite was still sent")
    }

    /// URLSession answers a cancelled task with its own error, not `CancellationError`. Taking it
    /// for a failure would copy the raw words over the clipboard while Return is pasting.
    func testACancelledNetworkRequestIsNotAFailure() async throws {
        struct CutOff: TextGenerating {
            func generate(_: GenerationRequest, onDelta: @escaping @Sendable (String) -> Void) async throws -> String {
                throw URLError(.cancelled)
            }
        }
        let fake = compiler(FakeSettings(.default), claude: CutOff())
        let sends = SendLog()
        do {
            _ = try await rewrite(said, at: .medium, with: fake, in: sends)
            XCTFail("expected a cancellation")
        } catch { XCTAssertEqual(error as? GenerationError, .cancelled) }
        XCTAssertNotNil(sends.last, "it was sent before it was cut off")

        XCTAssertTrue(DictationController.isCancellation(URLError(.cancelled)))
        XCTAssertFalse(DictationController.isCancellation(URLError(.timedOut)), "a real failure is still reported")
        XCTAssertFalse(DictationController.isCancellation(GenerationError.http(status: 529, message: "overloaded")))
        XCTAssertTrue(DictationController.isCancellation(URLError(.networkConnectionLost), taskIsCancelled: true))
    }

    /// Return or Esc before the request left: the row says it stayed, so it must then stay.
    func testNothingIsSentOnceTheRowIsWritten() async throws {
        let claude = RecordingGenerator { [rewritten] _ in rewritten }
        let fake = compiler(FakeSettings(.default), claude: claude)
        let sends = SendLog()
        let light = try await rewrite(said, at: .light, with: fake, in: sends)
        let row = try reopened(light, sends)
        XCTAssertEqual(HistoryFormat.sentLine(row), "Stayed on this Mac")
        do {
            _ = try await rewrite(said, at: .medium, with: fake, in: sends)
            XCTFail("expected a cancellation")
        } catch { XCTAssertTrue(DictationController.isCancellation(error)) }
        XCTAssertEqual(claude.requests.count, 0)
    }

    func testARewriteThatWasReplacedCanNoLongerSend() throws {
        let sends = SendLog()
        let replaced = SendLog(partOf: sends)
        replaced.close()
        let sent = SendLog.Sent(choice: .init(provider: .subscription, escalated: false), requestJSON: "{}")
        XCTAssertThrowsError(try replaced.note(sent))
        XCTAssertNil(sends.last)
        try SendLog(partOf: sends).note(sent)
        XCTAssertEqual(sends.last, sent, "the next rewrite is not affected")
    }

    // MARK: Checks that failed

    func testARejectedRewriteCleanedUpHereStillSaysItWasSent() async throws {
        let fake = compiler(FakeSettings(.default), claude: RecordingGenerator { _ in "Sure! Here is a poem about 4711 ducks." })
        let sends = SendLog()
        let compiled = try await rewrite(said, at: .medium, with: fake, in: sends)
        XCTAssertNotNil(compiled.guardrailReason)
        XCTAssertEqual(card(compiled, sends), HUDCopy.source(for: .subscription))
        assertSent(try reopened(compiled, sends))
    }

    // MARK: The dimmed card

    func testTheDimmedCardNeverClaimsTheWordsStayed() {
        let light = CompiledPrompt(text: said, level: .light)
        let shown = DictationController.dictationPreview(light, destination: .message, attempted: .light, sent: nil)
        XCTAssertEqual(shown.source, "Stayed on this Mac.")
        let waiting = DictationController.rewritingPreview(shown, at: .medium, sent: nil)
        XCTAssertTrue(waiting.isStale)
        XCTAssertFalse(waiting.source.contains("Stayed"))
        let sent = SendLog.Sent(choice: .init(provider: .subscription, escalated: false), requestJSON: "{}")
        XCTAssertEqual(DictationController.rewritingPreview(shown, at: .medium, sent: sent).source, HUDCopy.source(for: .subscription))
    }

    func testTheOverlayHearsOfASendAsItHappens() async throws {
        let told = expectation(description: "told")
        let log = SendLog(partOf: SendLog()) { sent in
            XCTAssertEqual(sent.choice.provider, .subscription)
            told.fulfill()
        }
        let fake = compiler(FakeSettings(.default), claude: RecordingGenerator { [rewritten] _ in rewritten })
        _ = try await log.track {
            try await fake.compile(CompileRequest(transcript: said, level: .medium, destination: "message"))
        }
        await fulfillment(of: [told], timeout: 1)
    }

    // MARK: Smart Paste

    private func pasteRow(_ result: SmartPasteResult) throws -> DictationRecord {
        let row = result.record(id: "row", instruction: "shorter", destination: .message, status: .inserted)
        let queue = try Database.makeQueue(path: nil)
        try queue.write { try row.insert($0) }
        return try XCTUnwrap(try HistoryStore.recent(in: queue).first).record
    }

    private func paster(_ generator: any TextGenerating) -> SmartPaster {
        // A settings store of its own: never the app's.
        let suite = "WhereTheWordsWentTests"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let consent = SmartPasteConsent(defaults: defaults)
        _ = consent.requestPermission(for: .subscription)
        _ = consent.requestPermission(for: .subscription)
        return SmartPaster(provider: .subscription, generator: generator, consent: consent)
    }

    private let clip = SmartPasteRequest(clip: "a long message about the login bug", instruction: "shorter", destination: .message)

    func testAPasteWhoseAnswerWasRejectedWasStillSent() async throws {
        let result = try await paster(RecordingGenerator { _ in "Sure! Here's a shorter version you could use." }).paste(clip)
        guard case .fellBack = result.outcome else { return XCTFail("expected a fallback") }
        XCTAssertEqual(DictationController.pasteSource(result, isEdit: false), HUDCopy.pasteSource(for: .subscription, rewritten: true))
        assertSent(try pasteRow(result))
        // Tab to the copied form: still sent.
        assertSent(try pasteRow(result.showing(asCopied: true)))
    }

    func testAPasteThatFailedAfterSendingDoesNotSayItStayed() throws {
        let smart = paster(RecordingGenerator())
        let result = smart.unchanged(clip, note: "x", afterFailing: GenerationError.http(status: 529, message: "overloaded"))
        XCTAssertEqual(result.insertText, clip.clip)
        XCTAssertTrue(DictationController.pasteSource(result, isEdit: false).contains("may have reached your Claude subscription"))
        assertSent(try pasteRow(result))
        for unsent in [smart.unchanged(clip, note: nil),
                       smart.unchanged(clip, note: "x", afterFailing: GenerationError.missingAPIKey),
                       smart.unchanged(clip, note: "x", afterFailing: GenerationError.commandNotFound)] {
            XCTAssertEqual(DictationController.pasteSource(unsent, isEdit: false), "Stayed on this Mac.")
            XCTAssertEqual(HistoryFormat.sentLine(try pasteRow(unsent)), "Stayed on this Mac")
        }
    }

    // MARK: Screenshot

    func testAScreenshotPromptSaysWhereItsWordsReallyWent() {
        let planned = RoutingGenerator.Choice(provider: .subscription, escalated: false)
        let sent = SendLog.Sent(choice: .init(provider: .apiKey, escalated: false), requestJSON: "{}")
        XCTAssertEqual(DictationController.fixWentTo(sent, planned: planned)?.provider, .apiKey)
        XCTAssertEqual(DictationController.fixWentTo(nil, planned: planned)?.provider, .local)
        XCTAssertNil(DictationController.fixWentTo(nil, planned: nil))
    }
}
