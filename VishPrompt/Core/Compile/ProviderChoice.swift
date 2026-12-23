import Foundation

/// Where rewrites are sent.
enum ProviderChoice: String, Codable, Sendable, CaseIterable {
    /// Nothing leaves the Mac. Mechanical cleanup only, and instant.
    case local
    /// The `claude` command line tool, billed against your Claude subscription.
    case subscription
    /// The Anthropic API, billed per token against a key.
    case apiKey

    var displayName: String {
        switch self {
        case .local: "On this Mac"
        case .subscription: "My Claude subscription"
        case .apiKey: "Anthropic API key"
        }
    }

    var summary: String {
        switch self {
        case .local:
            "Instant and free. Removes fillers and stutters, applies spoken punctuation, fixes capitalisation. Cannot resolve a self-correction, so those go to a model."
        case .subscription:
            "The same models, billed against your Claude plan rather than per token. Slower, so it suits a compiled prompt you preview rather than a quick message."
        case .apiKey:
            "The fastest option. Costs a fraction of a cent per dictation."
        }
    }

    /// The speed the user should expect, for the settings window.
    var latencyNote: String {
        switch self {
        case .local: "instant"
        case .subscription: "first words ≈3 s · done in 6–10 s"
        case .apiKey: "first words ≈1 s · done in 1–2 s"
        }
    }
}

/// How the app picks a provider for a given edit level.
///
/// The default is a mix rather than a single choice, because the levels have opposite needs.
/// Cleaning up "hey can you send me the figma link" has to feel instant and happens constantly;
/// restructuring a rambling request into a prompt is worth waiting for and happens rarely, and
/// you are looking at a preview while it works.
struct ProviderPolicy: Codable, Sendable, Equatable {
    /// Used for LIGHT edits, where the work is mechanical.
    var fastPath: ProviderChoice = .local
    /// Used for MEDIUM and FULL, where judgement is needed.
    var compilePath: ProviderChoice = .subscription

    static let `default` = ProviderPolicy()

    /// Everything through the API: the fastest configuration, and the one that costs money.
    static let allAPI = ProviderPolicy(fastPath: .apiKey, compilePath: .apiKey)

    /// Nothing leaves the Mac at all. Self-corrections stay unresolved.
    static let offline = ProviderPolicy(fastPath: .local, compilePath: .local)

    func provider(for level: EditLevel) -> ProviderChoice {
        switch level {
        case .verbatim, .light: fastPath
        case .medium, .full, .technical: compilePath
        }
    }
}

/// Routes each request to the provider the policy names, and escalates when the local path
/// admits it cannot do the job.
struct RoutingGenerator: TextGenerating {
    var policy: ProviderPolicy
    var local: any TextGenerating
    var subscription: any TextGenerating
    var api: any TextGenerating
    /// The level this request is for, since the routing depends on it.
    var level: EditLevel
    /// Whether an Anthropic key is stored, which decides where an escalation goes.
    var apiKeyAvailable: @Sendable () -> Bool = { APIKeyCache.shared.hasKey }

    init(
        policy: ProviderPolicy,
        level: EditLevel,
        local: any TextGenerating = LocalGenerator(),
        subscription: any TextGenerating = ClaudeCLIGenerator(),
        api: any TextGenerating = ClaudeGenerator()
    ) {
        self.policy = policy
        self.level = level
        self.local = local
        self.subscription = subscription
        self.api = api
    }

    /// Which provider a request goes to, and whether it was escalated from local.
    struct Choice: Equatable, Sendable {
        var provider: ProviderChoice
        var escalated: Bool
    }

    /// The routing decision on its own, so the overlay can say where the words went using the
    /// same rule that sent them there.
    ///
    /// The local path handles disfluencies and punctuation, not judgement. When the transcript
    /// contains a self-correction, resolving it wrongly would silently change what the user
    /// meant, so it goes to whichever model the compile path uses.
    ///
    /// An escalation goes to the API when a key is stored: resolving "nine, no wait, ten" in a
    /// quick message is a 1 to 2 second job there and 6 to 10 seconds through the subscription.
    /// Without a key it goes to the compile path, and the overlay says so while it works.
    static func choice(
        policy: ProviderPolicy,
        level: EditLevel,
        transcript: String?,
        apiKeyAvailable: Bool = APIKeyCache.shared.hasKey
    ) -> Choice {
        let planned = policy.provider(for: level)
        if planned == .local, policy.compilePath != .local,
           let transcript, LocalCleanup.needsModel(transcript) {
            return Choice(provider: apiKeyAvailable ? .apiKey : policy.compilePath, escalated: true)
        }
        return Choice(provider: planned, escalated: false)
    }

    func generate(
        _ request: GenerationRequest,
        onDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let decision = Self.choice(policy: policy, level: level, transcript: LocalGenerator.transcript(in: request.user), apiKeyAvailable: apiKeyAvailable())
        if decision.escalated {
            Log.compile.info("Self-correction detected; escalating from local to \(self.policy.compilePath.rawValue, privacy: .public)")
        }
        guard decision.provider != .local else {
            return try await local.generate(request, onDelta: onDelta)
        }

        // Written down before it leaves, so the card and the history are right even if the
        // answer never comes back.
        let sent = SendLog.Sent(choice: decision, requestJSON: request.auditJSON())
        try SendLog.current?.note(sent)
        do {
            let remote = decision.provider == .subscription ? subscription : api
            return try await remote.generate(request, onDelta: onDelta)
        } catch let error as GenerationError where error.isBeforeSending {
            SendLog.current?.withdraw(sent)
            throw error
        }
    }
}
