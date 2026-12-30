import AVFoundation
import FluidAudio
import XCTest
@testable import VishPrompt

/// The live preview listens only while its own dictation is being spoken. A very short press can
/// end while the model is still loading, and starting and stopping can reach the preview in
/// either order.
@MainActor
final class LivePreviewTests: XCTestCase {
    private let model = SlowModel()
    private lazy var preview = StreamingTranscriber(makeManager: { [model] in model })

    func testAPressThatEndsWhileTheModelLoadsIsNotListenedTo() async throws {
        let audio = Audio()
        let begin = start(1, audio)
        try await until("the model is loading") { await self.model.isLoading }
        await preview.stop(1)
        await model.finishLoading()
        try await begin.value
        await settle()
        XCTAssertEqual(audio.reads, 0, "still checking for audio after the key came up")
    }

    func testAPressThatEndsBeforeThePreviewStartsIsNotListenedTo() async throws {
        await model.finishLoading()
        let audio = Audio()
        await preview.stop(1)
        try await start(1, audio).value
        await settle()
        XCTAssertEqual(audio.reads, 0, "still checking for audio after the key came up")
    }

    func testStoppingAnOldDictationLateLeavesTheNewOneListening() async throws {
        await model.finishLoading()
        let audio = Audio()
        try await start(2, audio).value
        await preview.stop(1)
        await settle()
        XCTAssertGreaterThan(audio.reads, 0, "the old dictation stopped the new one's preview")
        await preview.stop(2)
    }

    func testAnOldDictationStartingLateDoesNotReplaceTheNewOne() async throws {
        await model.finishLoading()
        let old = Audio(), new = Audio()
        try await start(2, new).value
        try await start(1, old).value
        await settle()
        XCTAssertEqual(old.reads, 0)
        XCTAssertGreaterThan(new.reads, 0)
        await preview.stop(2)
    }

    func testADictationIsListenedToUntilItStops() async throws {
        let audio = Audio()
        let begin = start(1, audio)
        try await until("the model is loading") { await self.model.isLoading }
        await model.finishLoading()
        try await begin.value
        await settle()
        XCTAssertGreaterThan(audio.reads, 0)
        await preview.stop(1)
        let reads = audio.reads
        await settle()
        XCTAssertEqual(audio.reads, reads)
    }

    /// The model loaded for the short press is there for the next one, which works as usual.
    func testTheNextDictationIsListenedToAfterAShortPress() async throws {
        let first = Audio(), second = Audio()
        let begin = start(1, first)
        try await until("the model is loading") { await self.model.isLoading }
        await preview.stop(1)
        let next = start(2, second)
        await model.finishLoading()
        try await begin.value
        try await next.value
        await settle()
        XCTAssertEqual(first.reads, 0)
        XCTAssertGreaterThan(second.reads, 0)
        await preview.stop(2)
    }

    // MARK: Through the controller

    func testAShortPressStopsThePreview() async throws {
        let controller = controller()
        controller.startTurn(source: .fnHold, in: .unknown, app: "First")
        controller.startPreview(controller.current)
        try await until("the model is loading") { await self.model.isLoading }
        controller.handle(.discardCapture(reason: .tooShort))
        await model.finishLoading()
        try await feedAndSettle()
        let heard = await model.heard
        XCTAssertEqual(heard, 0, "audio was read after a short press")
    }

    /// The microphone gave nothing, so there is no transcript to make, but there is a preview to stop.
    func testARecordingWithNothingInItStopsThePreview() async throws {
        let controller = controller()
        await model.finishLoading()
        controller.startTurn(source: .fnHold, in: .unknown, app: "First")
        controller.startPreview(controller.current)
        await settle()
        controller.finish(samples: [], modifiers: .none)
        await settle()
        try await feedAndSettle()
        let heard = await model.heard
        XCTAssertEqual(heard, 0, "audio was read after the key came up")
    }

    // MARK: Helpers

    private let capture = AudioCapture()

    private func controller() -> DictationController {
        DictationController(
            surroundings: .init(capture: capture, streaming: preview, copyForUser: { _, _ in }, showsOverlay: false)
        )
    }

    /// Sound arriving in the microphone's buffer, which a preview still running would pick up.
    private func feedAndSettle() async throws {
        capture.beginAccumulating()
        [Float](repeating: 0.5, count: 1600).withUnsafeBufferPointer {
            capture.accept($0, seconds: 0.1, peak: 0.5, bufferEnd: nil)
        }
        await settle()
        capture.discard()
    }

    private func start(_ dictation: Int, _ audio: Audio) -> Task<Void, any Error> {
        Task { [preview] in
            try await preview.begin(dictation, drainingSamples: { audio.read() }, onPartial: { _ in })
        }
    }

    /// Long enough for a running preview to have looked for audio at least once.
    private func settle() async {
        try? await Task.sleep(for: StreamingTranscriber.drainInterval * 2.4)
    }

    private struct TimedOut: Error { let what: String }

    private func until(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(what: what)
    }
}

/// Counts how often the preview asked for audio.
private final class Audio: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var reads: Int { lock.withLock { count } }
    func read() -> [Float] {
        lock.withLock { count += 1 }
        return []
    }
}

/// Stands in for the speech model, and takes as long to load as the test says.
private actor SlowModel: StreamingAsrManager {
    let displayName = "Slow"
    private(set) var isLoading = false
    private(set) var heard = 0
    private var loaded = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func loadModels() async throws {
        guard !loaded else { return }
        isLoading = true
        await withCheckedContinuation { waiting.append($0) }
    }

    func finishLoading() {
        loaded = true
        isLoading = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func appendAudio(_ buffer: AVAudioPCMBuffer) throws { heard += Int(buffer.frameLength) }
    func processBufferedAudio() async throws {}
    func finish() async throws -> String { "" }
    func reset() async throws {}
    func cleanup() async {}
    func setPartialTranscriptCallback(_ callback: @escaping @Sendable (String) -> Void) {}
    func getPartialTranscript() -> String { "" }
}
