import Foundation

/// Compiles a transcript into the text the destination wants, and refuses to insert output
/// that shows a known failure mode.
///
/// The retry ladder is the important part. If the model answers the question, invents a file
/// name or starts writing prose, the output is thrown away and the same transcript is compiled
/// again one level lower. If that also fails, the raw transcript is inserted, because what the
/// user actually said is never wrong.
struct Compiler: PromptCompiling {
    /// Builds the generator for a given edit level. The default routes by policy: mechanical
    /// cleanup runs locally and instantly, real restructuring goes to a model.
    let generatorForLevel: @Sendable (EditLevel) -> any TextGenerating
    var guardrails: Guardrails = .default
    /// Whether a rejected attempt is retried at a lower level before falling back to raw text.
    var retriesOnce = true
    /// When set, a rejected attempt is retried here, as a LIGHT cleanup on this Mac, instead of
    /// with a second model call. A rejection means the model misbehaved; asking it again costs
    /// another 1 to 10 seconds for a result the local rules produce in microseconds. Not used
    /// when the transcript holds a self-correction, which only a model can resolve.
    var localRetry: (any TextGenerating)?

    /// One generator for every level, which is what the tests use.
    init(generator: any TextGenerating, guardrails: Guardrails = .default) {
        self.generatorForLevel = { _ in generator }
        self.guardrails = guardrails
    }

    /// Routes by policy, so LIGHT can be free and instant while FULL goes to a model.
    init(policy: ProviderPolicy, guardrails: Guardrails = .default) {
        self.generatorForLevel = { level in RoutingGenerator(policy: policy, level: level) }
        self.guardrails = guardrails
        self.localRetry = LocalGenerator()
    }

    /// Reads the policy on every request, so a provider changed in Settings applies to the next
    /// dictation. Where the words really went is noted by `RoutingGenerator` in `SendLog`.
    init(
        policySource: @escaping @Sendable () -> ProviderPolicy,
        guardrails: Guardrails = .default,
        route: @escaping @Sendable (ProviderPolicy, EditLevel) -> RoutingGenerator = { RoutingGenerator(policy: $0, level: $1) }
    ) {
        self.generatorForLevel = { level in route(policySource(), level) }
        self.guardrails = guardrails
        self.localRetry = LocalGenerator()
    }

    func compile(
        _ request: CompileRequest,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> CompiledPrompt {
        let transcript = request.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            return CompiledPrompt(text: "", level: request.level)
        }
        // Verbatim never reaches a model: that is the whole promise of the level.
        guard request.level != .verbatim else {
            onPartial(transcript)
            return CompiledPrompt(text: transcript, level: .verbatim)
        }

        var attempt = request
        attempt.transcript = transcript
        var firstRejection: String?

        for round in 0...(retriesOnce ? 1 : 0) {
            let generation = GenerationRequest(
                system: SystemPrompt.core,
                user: SystemPrompt.userMessage(for: attempt),
                model: ModelChoice.forLevel(attempt.level),
                maxTokens: SystemPrompt.maxTokens(for: transcript)
            )

            // Each attempt accumulates its own text, so a rejected attempt's partial output
            // is replaced in the overlay rather than appended to.
            let accumulator = PartialText()
            let generator = generatorForLevel(attempt.level)
            let output: String
            do {
                output = try await generator.generate(generation) { delta in
                    onPartial(accumulator.append(delta))
                }
            } catch is CancellationError {
                throw GenerationError.cancelled
            } catch let error as URLError where error.code == .cancelled {
                // How URLSession reports that its task was cancelled.
                throw GenerationError.cancelled
            }

            let verdict = guardrails.check(
                output: output,
                transcript: transcript,
                vocabulary: attempt.vocabulary + attempt.guardrailTerms
            )
            if verdict.passed {
                return CompiledPrompt(
                    text: output.trimmingCharacters(in: .whitespacesAndNewlines),
                    level: attempt.level,
                    usedRawFallback: false,
                    guardrailReason: firstRejection,
                    requestJSON: generation.auditJSON()
                )
            }

            firstRejection = firstRejection ?? verdict.reason
            Log.compile.error("Guardrail rejected \(attempt.level.rawValue, privacy: .public) output: \(verdict.reason ?? "unknown", privacy: .public)")

            if round == 0, retriesOnce, let localRetry, !LocalCleanup.needsModel(transcript),
               let local = try await localAttempt(localRetry, request: attempt, transcript: transcript, onPartial: onPartial) {
                return CompiledPrompt(
                    text: local,
                    level: .light,
                    usedRawFallback: false,
                    guardrailReason: firstRejection,
                    requestJSON: generation.auditJSON()
                )
            }

            let lower = attempt.level.lowered
            // Nothing left to step down to, so stop here and use the transcript.
            if round == 0, lower != attempt.level, lower != .verbatim {
                attempt.level = lower
                continue
            }
            break
        }

        // The floor: what the user said. Never wrong, only unpolished.
        Log.compile.info("Falling back to the raw transcript")
        onPartial(transcript)
        return CompiledPrompt(
            text: transcript,
            level: .verbatim,
            usedRawFallback: true,
            guardrailReason: firstRejection,
            requestJSON: nil
        )
    }
}


extension Compiler {
    /// A LIGHT cleanup on this Mac, checked by the same guardrails. Nil if even that fails.
    private func localAttempt(
        _ generator: any TextGenerating,
        request: CompileRequest,
        transcript: String,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> String? {
        var light = request
        light.level = .light
        let generation = GenerationRequest(
            system: SystemPrompt.core,
            user: SystemPrompt.userMessage(for: light),
            model: ModelChoice.forLevel(.light),
            maxTokens: SystemPrompt.maxTokens(for: transcript)
        )
        let output = try await generator.generate(generation) { delta in onPartial(delta) }
        let verdict = guardrails.check(output: output, transcript: transcript, vocabulary: light.vocabulary + light.guardrailTerms)
        guard verdict.passed else { return nil }
        Log.compile.info("Retried on this Mac instead of a second model call")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Accumulates streamed deltas for one attempt.
private final class PartialText: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ delta: String) -> String {
        lock.lock(); defer { lock.unlock() }
        text += delta
        return text
    }
}
