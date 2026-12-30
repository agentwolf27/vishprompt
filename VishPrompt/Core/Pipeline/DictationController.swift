import AppKit
import GRDB
import Observation
import SwiftUI

/// Drives one dictation from key-down to inserted text, and owns the overlay's state.
///
/// The order here is what the latency budget depends on: the focused window is sampled on
/// key-down while the user's app still owns focus, capture starts immediately, the transcript
/// is produced the moment the key comes up, and the compiled text streams into the overlay
/// while its tail is still being generated.
@MainActor
@Observable
final class DictationController {
    private(set) var hud: HUDState = .hidden {
        didSet {
            let phase = HUDPhase(hud)
            if phase != hudPhase { hudPhase = phase }
        }
    }
    /// `hud` reduced to what the menu bar icon shows, so the icon is redrawn when the state
    /// changes and not on every tick of the level meter.
    private(set) var hudPhase: HUDPhase = .idle
    /// Mode, destination and take length, for the capsule's copy.
    private(set) var hudContext = HUDContext()
    private(set) var lastError: String?
    /// Progress while the speech model downloads, for the setup window.
    private(set) var modelProgress: Double?
    /// Why the speech model failed to download or load, for the setup window's Retry row.
    private(set) var modelFailure: String?
    /// The project words the last dictation used, for the Vocabulary pane.
    private(set) var lastVocabulary: VocabularySnapshot?

    @ObservationIgnored private let capture: AudioCapture
    @ObservationIgnored private let transcriber: any Transcriber
    @ObservationIgnored private let compiler: any PromptCompiling
    @ObservationIgnored private let inserter: Inserter
    @ObservationIgnored private let monitor: HotkeyMonitor
    @ObservationIgnored private let settings: DestinationSettings
    /// The history to write to. Nil means the app's own, once it has been opened.
    @ObservationIgnored private let history: DatabaseQueue?
    /// Hands words back on the clipboard when they could not be inserted.
    @ObservationIgnored private let copyForUser: @MainActor (String, Bool) -> Void
    /// How long a card waits for an answer before it lets the preview keys go.
    @ObservationIgnored private let previewLifetime: TimeInterval
    @ObservationIgnored private let countShortCancel: @MainActor () -> Void
    /// False in tests, which read `hud` and put nothing on the user's screen.
    @ObservationIgnored private let showsOverlay: Bool
    @ObservationIgnored private var panel: HUDPanel?
    /// Weak handle to self, shared by the hotkey callback and the overlay's root view.
    @ObservationIgnored private let selfBox: ControllerBox

    /// The dictation the overlay belongs to. Replaced at every key-down.
    @ObservationIgnored private(set) var current = DictationTurn()
    /// The dictation that pausing let go, until another one starts. The overlay is free for what
    /// became of its words, and a password field in front now is beside them.
    @ObservationIgnored private weak var pausedTurn: DictationTurn?
    /// The last message to say that a dictation's words were copied before any paste was tried, or
    /// after its rewrite failed, and whose they were.
    @ObservationIgnored private var saidCopied: (number: Int, message: HUDState)?
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var activeWork: Task<Void, Never>?
    /// Collecting the last words after the key came up.
    @ObservationIgnored private var postRoll: Task<Void, Never>?
    @ObservationIgnored private var previewTimeout: Task<Void, Never>?
    @ObservationIgnored private let vocabulary = VocabularyCache()
    @ObservationIgnored private let streaming: StreamingTranscriber
    @ObservationIgnored private var triggerHealth = TriggerHealth()
    @ObservationIgnored private var currentTrigger: TriggerKey
    /// Set when the trigger looks like it is firing while the user types, for the setup window.
    private(set) var triggerWarning: String?
    /// The dictation waiting for the user to press Return.
    @ObservationIgnored private var pending: Pending?
    /// Builds the paster per request, so a provider changed in Settings applies immediately.
    @ObservationIgnored private let makePaster: @Sendable () -> SmartPaster

    private struct Pending {
        let turn: DictationTurn
        var transcript: Transcript
        var compiled: CompiledPrompt
        var destination: Destination
        /// The app this text was compiled for, so it is never pasted somewhere else.
        var bundleIdentifier: String?
        /// Present when this preview is a Smart Paste rather than a dictation.
        var paste: PastePreview?
        /// Present when this preview is a screenshot turned into a prompt.
        var fix: FixPreview?
        /// The level the user asked for, which a guardrail may have lowered in `compiled`.
        var requestedLevel: EditLevel = .verbatim
        /// Every level compiled so far, so moving back is instant.
        var levels = PreviewLevels()
        /// What any version of this dictation has sent. Shared by every copy of this value, so a
        /// rewrite that never finishes still counts.
        var sends: SendLog
    }

    /// What the dictation being rewritten has sent, and what its latest rewrite has.
    @ObservationIgnored private var currentSends: SendLog?
    @ObservationIgnored private var rewriteSends: SendLog?

    /// The preview on screen, so ↑ and ↓ can redraw it scrolled.
    @ObservationIgnored private var lastPreview: PreviewHUD?
    /// The palm gesture about to start a session, set just before its tap is reported.
    @ObservationIgnored private var pendingPalmSource: StartSource?
    /// Whether anything has been heard since the capture began, for the tap-session guard.
    @ObservationIgnored private var heardSpeech = false
    /// The last insert, for the 30 s ⌘Z window.
    @ObservationIgnored private var lastInsert: (id: String, bundle: String?, at: Date)?
    /// The capsule waiting to appear, for triggers that may turn out to be a shortcut.
    @ObservationIgnored private var revealTask: Task<Void, Never>?

    /// A screenshot prompt waiting in the preview. Tab drops or restores the screenshot text.
    struct FixPreview {
        var result: ScreenshotPromptResult
        var showingWithout: Bool
        var heard: String
        /// The level the words were sent at, which a rejected rewrite does not end up with.
        var attempted: EditLevel
        /// Where the words went, decided as they were sent: Settings can change while the card is up.
        var choice: RoutingGenerator.Choice?

        var text: String { showingWithout ? result.withoutScreenshot : result.text }
    }

    /// Notices when a screenshot was just copied, so "fix this" can pick it up.
    @ObservationIgnored private let readClipboard: @MainActor () -> ClipContent
    @ObservationIgnored private let clipboardWatcher = ClipboardWatcher()
    /// A screenshot copied longer ago than this is not picked up by an ordinary dictation:
    /// "fix this" should never fix last hour's error.
    private static let freshScreenshot: TimeInterval = 120

    /// A Smart Paste waiting in the preview. Tab flips between the two forms.
    private struct PastePreview {
        var result: SmartPasteResult
        var showingAsCopied: Bool
        /// An edit of the selection rather than a paste of the clipboard.
        var purpose: SmartPasteRequest.Purpose = .paste
        var isEdit: Bool { purpose == .edit }

        /// What history should keep for whichever form is on screen. Never a restored secret.
        var historyResult: SmartPasteResult { result.showing(asCopied: showingAsCopied) }
    }

    /// How long hands-free recording tolerates silence before stopping on its own, or nil when
    /// only a tap, the trigger or Escape ends it. Read at each key-down from Settings → How
    /// you start talking, so a change applies to the next session, not one in progress.
    @ObservationIgnored private var silenceLimit: TimeInterval? = 1.2

    /// A hold longer than this finishes the dictation by itself.
    ///
    /// A key-up can genuinely go missing: Secure Event Input suppresses key events entirely, so
    /// releasing a non-modifier trigger while a password field has focus is never seen. Without
    /// a ceiling the gesture stays held forever, audio accumulates at roughly 64 MB an hour, and
    /// Escape cannot rescue it because Escape is suppressed too. Five minutes is well past any
    /// real dictation.
    private let maximumHold: TimeInterval = 300

    /// What a dictation touches on the Mac besides the focused app, so a test can keep it off the
    /// microphone, the user's history, their clipboard and their screen. One optional value
    /// rather than five defaults: see the compiler crash noted in `init`.
    @MainActor
    struct Surroundings {
        var capture = AudioCapture()
        /// Shows the words while they are spoken.
        var streaming = StreamingTranscriber()
        /// Nil means the app's own history.
        var history: DatabaseQueue?
        /// The words, and whether to mark them as secret so clipboard managers skip them.
        var copyForUser: @MainActor (String, Bool) -> Void = { TextRescue.copy($0, concealed: $1) }
        var previewLifetime: TimeInterval = 90
        /// A short dictation was cancelled with Escape.
        var countShortCancel: @MainActor () -> Void = { ShortCancelCounter().increment() }
        var showsOverlay = true
        var readClipboard: @MainActor () -> ClipContent = { ClipboardReader.read() }
    }

    init(
        transcriber: any Transcriber = ParakeetTranscriber(),
        compiler: any PromptCompiling = Compiler(policySource: ProviderSettings.live),
        inserter: Inserter = Inserter(),
        settings: DestinationSettings = DestinationSettings(),
        trigger: TriggerKey = .fn,
        makePaster: (@Sendable () -> SmartPaster)? = nil,
        surroundings: Surroundings? = nil
    ) {
        let surroundings = surroundings ?? Surroundings()
        self.capture = surroundings.capture
        self.streaming = surroundings.streaming
        self.history = surroundings.history
        self.copyForUser = surroundings.copyForUser
        self.previewLifetime = surroundings.previewLifetime
        self.countShortCancel = surroundings.countShortCancel
        self.showsOverlay = surroundings.showsOverlay
        self.readClipboard = surroundings.readClipboard
        self.transcriber = transcriber
        self.compiler = compiler
        self.inserter = inserter
        self.settings = settings
        self.currentTrigger = trigger
        // Optional rather than a closure default: Swift 6.1 crashes in SILGen on a closure
        // default argument reached through AppDelegate's lazy property.
        self.makePaster = makePaster ?? { SmartPaster(policy: ProviderSettings.live()) }

        // The monitor needs a callback at construction, but that callback needs the controller.
        // A box breaks the cycle without leaving either side optional for the rest of its life.
        let box = ControllerBox()
        self.monitor = HotkeyMonitor(trigger: trigger) { action in
            // The tap's run loop source is on the main run loop, so this already runs on the
            // main thread. Asserting that preserves event order, which a Task hop would not.
            MainActor.assumeIsolated {
                box.controller?.handle(action)
            }
        }
        self.selfBox = box
        box.controller = self
        monitor.setUndoHandler {
            MainActor.assumeIsolated { box.controller?.noteUndoKey() }
        }
    }

    /// ⌘Z anywhere. Within 30 s of an insert, in the app the text went into, the row is marked.
    /// The app cannot know the undo was of its paste; the column is named as the signal it is.
    private func noteUndoKey() {
        guard let last = lastInsert,
              UndoWindow.counts(insertedAt: last.at, now: Date(), insertedInto: last.bundle,
                                frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        else { return }
        lastInsert = nil
        guard let queue = history ?? Database.queue else { return }
        Task.detached {
            do { try await HistoryStore.markUndo(id: last.id, in: queue) } catch {
                Log.db.error("Could not mark undo: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Lifecycle

    func start() throws {
        Log.app.info("DictationController.start: preparing audio")
        capture.prepare()
        capture.observeDeviceChanges()
        clipboardWatcher.start()
        Log.app.info("DictationController.start: audio prepared, starting monitor")
        try monitor.start()
        chassisTapTrigger.setDictationRunning(true)
    }

    func stop() {
        chassisTapTrigger.setDictationRunning(false)
        // A recording ends as Escape ends it, so pausing keeps a long one. (Quitting doesn't wait for
        // it to be transcribed.) Anything later is let go as a new dictation lets it go: once paused
        // nothing may be typed, and no key can answer a card. Before `shutdown`, because the
        // recording is taken from the microphone here.
        let isRecording = capture.isCapturing && postRoll == nil
        monitor.stop()
        if !isRecording {
            letGo()
            // Not when pausing again with nothing started since.
            if current.startedAt != nil { pausedTurn = current }
            current = DictationTurn()
            // The one started ahead for a Smart Paste or an edit; no longer current, it won't end it.
            CLIPrespawner.shared.discard()
            // At once: a paste that fails right after this has to find the overlay free.
            hideNow()
        }
        clipboardWatcher.stop()
        capture.shutdown()
        meterTimer?.invalidate()
        panel?.dismiss()
    }

    /// Captures the next key press and reports it, for the setup window's key recorder.
    func recordNextKey(_ handler: @escaping @Sendable (TriggerKey) -> Void) {
        monitor.recordNextKey(handler)
    }

    func cancelKeyRecording() {
        monitor.cancelRecording()
    }

    /// Turns the palm-rest double tap on or off. Off by default.
    func setChassisTapEnabled(_ enabled: Bool) {
        chassisTapTrigger.setEnabled(enabled)
    }

    /// The optional second trigger. A double tap acts as a toggle press of the trigger, through
    /// the same gesture machine, so recording itself does not change.
    @ObservationIgnored
    private lazy var chassisTapTrigger = ChassisTapTrigger { [weak self] gesture in
        self?.handlePalmGesture(gesture)
    }

    /// The gestures' assignments or the sensitivity changed in Settings.
    func palmGesturesChanged() {
        chassisTapTrigger.gesturesChanged()
    }

    /// The Palm rest card's Test area: while set, gestures are shown there and run nothing.
    func setPalmTestObserver(_ observer: (@MainActor (PalmTestResult) -> Void)?) {
        chassisTapTrigger.testObserver = observer
    }

    /// A calibration run: while set, each double tap's knocks go here and run nothing.
    func setPalmCalibrationObserver(_ observer: (@MainActor ([KnockShape]) -> Void)?) {
        chassisTapTrigger.calibrationObserver = observer
    }

    /// A palm-rest gesture: does what it is assigned, through the same entry points as fn, fn+V
    /// and fn+R.
    private func handlePalmGesture(_ gesture: PalmGesture) {
        let dispatch = PalmDispatch.resolve(gesture, settings: PalmGestureSettings(), recording: monitor.isRecording) {
            if case .image = ClipboardReader.read() { return true }
            return false
        }
        switch dispatch {
        case .ignore:
            Log.tap.info("Palm rest: \(gesture.rawValue, privacy: .public) is off")
        case .stop:
            monitor.reportChassisTap()
        case let .start(chord):
            pendingPalmSource = StartSource(palm: gesture)
            monitor.reportChassisTap(chord: chord)
        case .needsScreenshot:
            show(.failed(message: PalmDispatch.noScreenshot))
            hide(after: HUDCopy.rescueDuration)
        }
    }

    func setTrigger(_ key: TriggerKey) {
        currentTrigger = key
        triggerHealth.reset()
        triggerWarning = nil
        monitor.setTrigger(key)
    }

    /// Watches for the trigger firing because the user is typing rather than dictating.
    private func noteCaptureLength(_ seconds: TimeInterval) {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        guard triggerHealth.record(duration: seconds, at: now) else { return }
        let message = triggerHealth.message(for: currentTrigger)
        triggerWarning = message
        Log.hotkey.error("\(message, privacy: .public)")
        show(.failed(message: message))
        hide(after: 4)
    }

    /// Downloads and loads the speech model, reporting progress for the setup window.
    func warmUp() async {
        modelFailure = nil
        do {
            try await transcriber.prepare { [weak self] fraction in
                Task { @MainActor in self?.modelProgress = fraction }
            }
            modelProgress = nil
            Log.stt.info("Speech model ready")
        } catch {
            modelProgress = nil
            lastError = error.localizedDescription
            modelFailure = error.localizedDescription
            Log.stt.error("Speech model failed to prepare: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Gesture handling

    func handle(_ action: HotkeyAction) {
        switch action {
        case .none:
            break

        case .startCapture:
            let source = monitor.startedByTap ? (pendingPalmSource ?? .palmDouble) : StartSource.fnHold
            pendingPalmSource = nil
            Log.app.info("Dictation started: \(source.rawValue, privacy: .public)")
            heardSpeech = false
            if source.isPalm, HandsFreeSettings().tapStartSound {
                // A short system sound, so a session a false tap started is noticed at once.
                NSSound(named: NSSound.Name("Tink"))?.play()
            }
            beginCapture(source: source)

        case .lockedOn:
            if !monitor.startedByTap {
                current.startSource = .fnDoubleTap
                Log.app.info("Dictation started: \(self.current.startSource.rawValue, privacy: .public)")
            }
            show(.listening(
                level: capture.currentLevel,
                seconds: elapsed,
                locked: true,
                partial: current.livePartial,
                mode: current.pasteRead != nil ? .paste : current.editRead != nil ? .edit : .dictate,
                app: current.listeningApp
            ))

        case .smartPaste:
            // Read now, while the user's copy is certainly still there: by key-up a paste or
            // another copy could have replaced it. But not inside this callback: an app that
            // promised its data lazily is asked for it on read, which can take long enough
            // for macOS to disable the tap. The task runs as soon as the callback returns.
            use(clip: Task { @MainActor in await self.usersClip() })
            Log.app.info("Smart Paste requested")
            prespawnForChord()

        case .editSelection:
            // Read the selection now, while it is certainly still selected. Off the callback,
            // like the clipboard: an Accessibility read or a ⌘C can take a moment.
            use(selection: Task { @MainActor [inserter] in
                await SelectionReader(turns: inserter.turns).read()
            })
            Log.app.info("Edit selection requested")
            prespawnForChord()

        case let .finishCapture(modifiers, _):
            finishCapture(modifiers: modifiers)

        case let .discardCapture(reason):
            CLIPrespawner.shared.discard()
            // A long recording cancelled by Escape is kept: transcribed, saved, copied. Beside a
            // password field it is not. Escape can't reach the app there, but Pause can.
            let heldFor = elapsed
            notePasswordField(current)
            if reason == .escape || reason == .paused, HUDCopy.keepsCancelled(seconds: heldFor), !current.wasBesidePasswordField {
                let samples = capture.stop()
                stopMeter()
                current.livePartial = ""
                stopPreview(current)
                clearPending()
                current.pasteRead = nil
                current.editRead = nil
                keepCancelled(samples)
                Log.app.info("Long dictation cancelled after \(Int(heldFor), privacy: .public)s; keeping the transcript")
                return
            }
            capture.discard(keepsLeadIn: reason == .tooShort)
            stopMeter()
            current.livePartial = ""
            stopPreview(current)
            clearPending()
            switch reason {
            case .tooShort:
                noteCaptureLength(0)
                hide(after: 0)
            case .shortcut:
                // ⌘C with Right Command, fn+Delete: the key went through; nothing to say.
                hide(after: 0)
            case .noSpeech:
                // A tap nobody meant, most likely. Nothing to say either.
                hide(after: 0)
            case .escape, .paused, .resynchronise:
                current.pasteRead = nil
                current.editRead = nil
                // A short cancel writes no row; it is counted, so Home can say how often.
                if reason == .escape { countShortCancel() }
                show(.cancelled)
                hide(after: 0.8)
            case .tooLong:
                show(.failed(message: "Stopped after \(Int(maximumHold / 60)) minutes"))
                hide(after: 2.5)
            }
            Log.app.info("Dictation discarded: \(reason.rawValue, privacy: .public)")

        case let .preview(key):
            handlePreview(key)
        }
    }

    /// Abandons the current dictation, wherever it has got to. What was said still goes to history,
    /// unless a password field was seen beside it. The caller replaces `current` before anything can wait:
    /// that is what stops the old one from being shown or inserted.
    private func letGo() {
        stopRewrite()
        activeWork = nil
        // Its last words may still be arriving. What it recorded is taken from the microphone here:
        // if the next dictation's fails to start, key-up must not find those words and use them.
        let replaced = current
        notePasswordField(replaced)
        if capture.isCapturing {
            if postRoll != nil {
                let samples = capture.stop()
                if !samples.isEmpty { Task { await self.run(replaced, samples: samples, modifiers: .none) } }
            } else {
                capture.discard()
            }
        }
        postRoll?.cancel()
        postRoll = nil
        // A card nobody answered is saved the way Escape saves it.
        if let pending { recordCancelled(pending) }
        // If the next microphone fails to start, no new preview replaces the old one.
        stopPreview(current)
        current.contextTask?.cancel()
        clearPending()
    }

    /// Forgets the last dictation and starts this one: everything a key-down does before the
    /// microphone. Apart from `beginCapture` so tests can overlap two dictations without one.
    func startTurn(source: StartSource, in frontmost: FocusContext, app: String?) {
        dismissTask?.cancel()
        // Without this the old one runs to completion and inserts its text while this one is still
        // recording.
        letGo()
        lastError = nil
        let turn = DictationTurn()
        turn.startSource = source
        turn.trace.mark(.keyDown)
        turn.startedAt = Date()
        turn.capturedContext = frontmost
        turn.recordedIdentity = AppIdentity.make(frontmost)
        turn.listeningApp = app
        current = turn
        pausedTurn = nil
        notePasswordField(turn)
    }

    /// Marks the words of the dictation on screen as private if a password field has the keyboard
    /// now. A field seen once counts, however briefly: what was said beside it can't be told apart
    /// from the rest. An older dictation is left as it is, because the field belongs to the newer.
    private func notePasswordField(_ turn: DictationTurn) {
        if isCurrent(turn) || turn === pausedTurn, inserter.isBesidePasswordField { turn.wasBesidePasswordField = true }
    }

    /// Gives back words that were not inserted, on the clipboard. Beside a password field they are
    /// marked as secret, so clipboard managers do not keep them.
    private func handBack(_ words: String, of turn: DictationTurn) {
        copyForUser(words, turn.wasBesidePasswordField || inserter.isBesidePasswordField)
    }

    /// Call it once the overlay says that this dictation's words are on the clipboard.
    private func noteCopyIsSaid(of turn: DictationTurn) {
        saidCopied = (turn.number, hud)
    }

    /// The overlay says that a newer dictation's words are on the clipboard. An older one that
    /// fails now leaves them there, because nothing could say that they had been replaced, and goes
    /// to history instead. One that history would not get is copied all the same.
    private func leavesNewerCopy(_ turn: DictationTurn, accepted: Bool) -> Bool {
        guard let saidCopied, (history ?? Database.queue) != nil,
              accepted || !turn.wasBesidePasswordField else { return false }
        return saidCopied.number > turn.number && saidCopied.message == hud
    }

    private func isCurrent(_ turn: DictationTurn) -> Bool { turn === current }

    /// Asked after every wait. Work can finish just as it is cancelled, and some of it takes no
    /// notice, so this is what stops a replaced dictation from being shown or inserted.
    private func checkCurrent(_ turn: DictationTurn) throws {
        try Task.checkCancellation()
        guard isCurrent(turn) else { throw CancellationError() }
    }

    /// What the user has on the clipboard. While the last dictation is still being pasted that is
    /// its words, for a moment, so this waits until the user's own copy is back.
    func usersClip() async -> ClipContent {
        await inserter.turns.take { self.readClipboard() }
    }

    /// This dictation is about the clipboard.
    func use(clip: Task<ClipContent, Never>) {
        current.pasteRead = clip
        hudContext.mode = .paste
    }

    /// This dictation is about the selected text.
    func use(selection: Task<SelectionContent, Never>) {
        current.editRead = selection
        hudContext.mode = .edit
    }

    private func beginCapture(source: StartSource) {
        // Only the cheap half here: this runs inside the event-tap callback, and a slow
        // callback makes macOS disable the tap, which loses the key-up and the dictation.
        let frontmost = FocusContextProvider.frontmost()
        startTurn(source: source, in: frontmost, app: NSWorkspace.shared.frontmostApplication?.localizedName)
        silenceLimit = HandsFreeSettings().silenceLimit
        hudContext = HUDContext(
            mode: .dictate,
            app: current.listeningApp,
            takeSeconds: nil,
            triggerName: currentTrigger.displayName,
            startedByTap: monitor.startedByTap,
            stopsOnPause: silenceLimit != nil,
            notch: NotchGeometry.pointerScreen.flatMap(NotchGeometry.layout(for:))
        )
        // Open the API connection while the user talks, if a rewrite may go there. Detached:
        // this runs inside the event-tap callback, and the first key read goes to the Keychain.
        let frontmostBundle = frontmost.bundleIdentifier
        Task.detached(priority: .utility) {
            let policy = ProviderSettings.live()
            ClaudeGenerator.prewarm(policy: policy)
            // Start the claude command now, if a compiled prompt through the subscription is
            // likely, so its second of start-up happens while the user talks.
            if let key = CLIPrespawner.keyDownGuess(policy: policy, frontmost: frontmostBundle, executable: ClaudeCLIGenerator.resolvedExecutable) {
                CLIPrespawner.shared.prepare(key)
            }
        }
        // The expensive half (ps, lsof, git, AppleScript) runs while the user is still
        // speaking and is joined only when the transcript is ready.
        current.contextTask = Task.detached(priority: .userInitiated) {
            FocusContextProvider.enrich(frontmost)
        }

        do {
            try capture.start()
            current.trace.mark(.captureStarted)
            revealListening()
            startPreview(current)
        } catch {
            lastError = error.localizedDescription
            show(.failed(message: error.localizedDescription))
            hide(after: 2.5)
            Log.audio.error("Capture failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Transcribes while the user is still talking, to show the words as they are spoken.
    func startPreview(_ turn: DictationTurn) {
        Task { [streaming, capture] in
            do {
                try await streaming.begin(turn.number, draining: capture) { partial in
                    Task { @MainActor in turn.livePartial = partial }
                }
            } catch {
                // The batch transcriber still runs at key-up, so this only costs the live
                // preview.
                Log.stt.error("Streaming session failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The recording is over without a transcript, so nothing more is listened to for it.
    private func stopPreview(_ turn: DictationTurn) {
        Task { [streaming] in await streaming.stop(turn.number) }
    }

    /// The key came up: take the audio, then work on it.
    func finishCapture(modifiers: GestureModifiers) {
        current.trace.mark(.keyUp)
        // The take's length stays on screen, frozen, while it transcribes and rewrites.
        hudContext.takeSeconds = elapsed
        stopMeter()
        // Show "Transcribing" straight away: the post-roll below is a real wait, and an
        // overlay still saying "Listening" after the key is up reads as a hang.
        show(.transcribing)
        // The last fraction of a second has been spoken but not yet delivered by the tap,
        // so stopping on the key-up alone truncates the final word.
        let turn = current
        notePasswordField(turn)
        postRoll = Task { [weak self] in
            guard let self else { return }
            let samples = await capture.stopAfterPostRoll()
            guard isCurrent(turn), !Task.isCancelled else {
                // Replaced just as its recording ended. The words still go to history.
                if !isCurrent(turn), !samples.isEmpty { await run(turn, samples: samples, modifiers: modifiers) }
                return
            }
            turn.trace.mark(.postRollDone)
            finish(samples: samples, modifiers: modifiers)
        }
    }

    func finish(samples: [Float], modifiers: GestureModifiers) {
        guard !samples.isEmpty else {
            stopPreview(current)
            hide(after: 0)
            return
        }
        show(.transcribing)

        activeWork?.cancel()
        let turn = current
        activeWork = Task { [weak self] in
            guard let self else { return }
            await self.run(turn, samples: samples, modifiers: modifiers)
        }
    }

    private func run(_ turn: DictationTurn, samples: [Float], modifiers: GestureModifiers) async {
        // Whatever this dictation did not use is ended, so no claude process outlives it.
        defer { if isCurrent(turn) { CLIPrespawner.shared.discard() } }
        // Whatever was transcribed, kept so a failure after this point can still hand it back.
        var spokenForThisRun = ""
        notePasswordField(turn)
        do {
            // The streaming model runs alongside the capture purely to show words as they are
            // spoken. The final transcript comes from the batch model, deliberately.
            //
            // Measured here rather than assumed: the batch model needs about 80 ms for ten
            // seconds of audio, so using the streamed text would save a saving nobody can
            // perceive — and it is measurably less accurate, turning "parser" into "passer" in
            // the integration tests. FluidAudio's own documentation says the offline model has
            // better long-form recall. Accuracy wins a trade that costs 80 ms.
            //
            // In a task of its own, because the speech model stops when it is cancelled and the
            // next dictation cancels this one. The recording exists nowhere else.
            let transcript: Transcript
            do {
                transcript = try await Task { [streaming, transcriber] in
                    try await KeyUpPath.transcribe(turn.number, samples: samples, streaming: streaming, transcriber: transcriber) { stage in
                        turn.trace.mark(stage)
                    }
                }.value
            } catch TranscriberError.audioTooShort where turn.pasteRead != nil || turn.editRead != nil {
                // A quick fn+V tap is a complete request with nothing said.
                transcript = Transcript(text: "", confidence: 1, audioDuration: 0, processingTime: 0)
            }
            turn.trace.mark(.transcriptReady)
            spokenForThisRun = transcript.text
            try checkCurrent(turn)
            let context = await turn.contextTask?.value ?? turn.capturedContext
            try checkCurrent(turn)
            turn.recordedIdentity = AppIdentity.make(context)
            // The family's settings, then this app's own writing rule if it has one.
            let destination = AppRules().apply(to: settings.apply(to: DestinationResolver.resolve(context)), for: turn.recordedIdentity)
            turn.destination = destination
            // From here the capsule names the destination ("into Claude Code"), not the app.
            hudContext.app = destination.displayName

            if let editRead = turn.editRead {
                let selection = await editRead.value
                try checkCurrent(turn)
                guard case let .text(selected) = selection else {
                    show(.failed(message: selection.message ?? "Nothing is selected."))
                    hide(after: HUDCopy.rescueDuration)
                    return
                }
                try await runSmartPaste(
                    turn,
                    clip: .text(selected),
                    transcript: transcript,
                    destination: destination,
                    context: context,
                    purpose: .edit
                )
                return
            }

            if let pasteRead = turn.pasteRead {
                try await runSmartPaste(
                    turn,
                    clip: await pasteRead.value,
                    transcript: transcript,
                    destination: destination,
                    context: context
                )
                return
            }

            guard !transcript.isEmpty else {
                show(.failed(message: "Nothing was said"))
                hide(after: 1.5)
                return
            }

            // Said to a coding agent moments after copying a screenshot: the screenshot is
            // what "this" means. Holding Shift for verbatim opts out.
            if !modifiers.contains(.shift),
               SmartPaster.agentDestinations.contains(destination.id),
               let age = clipboardWatcher.imageAge(), age <= Self.freshScreenshot,
               case let clip = await usersClip() {
                try checkCurrent(turn)
                if case let .image(data) = clip {
                    try await runFix(turn, image: data, transcript: transcript, destination: destination, context: context, modifiers: modifiers)
                    return
                }
            }

            let (compiled, attempted) = try await compile(
                turn,
                transcript: transcript.text,
                destination: destination,
                context: context,
                modifiers: modifiers,
                sends: turn.sends
            )
            turn.compiled = compiled
            try checkCurrent(turn)
            turn.trace.mark(.compileDone)

            if Self.needsPreview(destinationRequires: destination.requiresPreview, startedByTap: turn.startSource.isPalm,
                                 technical: attempted == .technical) {
                var levels = PreviewLevels()
                levels.store(compiled, requested: attempted)
                turn.previewSignals = PreviewSignals(levelsTried: [attempted])
                pending = Pending(
                    turn: turn,
                    transcript: transcript,
                    compiled: compiled,
                    destination: destination,
                    bundleIdentifier: context.bundleIdentifier,
                    requestedLevel: attempted,
                    levels: levels,
                    sends: turn.sends
                )
                monitor.setPreviewMode(true)
                startPreviewTimeout()
                turn.trace.mark(.previewShown)
                showPreview(Self.dictationPreview(compiled, destination: destination, attempted: attempted, sent: turn.sends.last))
                Log.timing.info("Preview ready: \(turn.trace.summary(), privacy: .public)")
            } else {
                try await insert(
                    turn,
                    compiled,
                    transcript: transcript,
                    destination: destination,
                    sends: turn.sends,
                    intendedFor: context.bundleIdentifier
                )
            }

        } catch where Self.isCancellation(error) || !isCurrent(turn) {
            // Superseded by a newer dictation, which now owns the overlay. Touching it here
            // would hide the overlay of the recording that is still in progress.
            if !isCurrent(turn) { recordReplaced(turn, said: spokenForThisRun) }
        } catch {
            // The words were heard; a provider failing must not lose them.
            report(error, in: turn, rescuing: turn.pasteRead == nil ? spokenForThisRun : nil)
        }
    }

    /// Whether the result waits in the preview card for Return. A destination may ask for it;
    /// a session a palm-rest tap started always gets it, because a tap can be a false one on a
    /// soft surface, and what the room said must never be typed into an app without a key press
    /// (Vish, 2026-10-26). The card copies the text and expires on its own; it never inserts.
    /// A Technical rewrite always gets it too: it is the one level that replaces the speaker's
    /// words with terms they did not say, so a wrong term is seen before it lands.
    nonisolated static func needsPreview(destinationRequires: Bool, startedByTap: Bool, technical: Bool) -> Bool {
        destinationRequires || startedByTap || technical
    }

    /// Transcribes a long recording the user cancelled, saves it as cancelled and copies it.
    func keepCancelled(_ samples: [Float]) {
        show(.transcribing)
        activeWork?.cancel()
        let turn = current
        activeWork = Task { [weak self] in
            guard let self else { return }
            do {
                // In a task of its own, because the speech model stops when it is cancelled and
                // the next dictation cancels this one. The recording exists nowhere else.
                let transcriber = self.transcriber
                let transcript = try await Task {
                    try await transcriber.transcribe(samples: samples, hints: .none)
                }.value
                guard !transcript.isEmpty else {
                    guard isCurrent(turn), !Task.isCancelled else { return }
                    self.show(.cancelled)
                    self.hide(after: 0.8)
                    return
                }
                // The same rule as when it was cancelled: a password field may have come up since.
                notePasswordField(turn)
                guard !turn.wasBesidePasswordField else {
                    guard isCurrent(turn), !Task.isCancelled else { return }
                    self.show(.cancelled)
                    self.hide(after: 0.8)
                    return
                }
                // Another dictation may have started since. This one still goes to history, but
                // it was cancelled, so it does not take the clipboard from behind the new one.
                self.record(
                    turn,
                    transcript: transcript,
                    compiled: CompiledPrompt(text: transcript.text, level: .verbatim),
                    destination: .document,
                    status: .cancelled,
                    sends: turn.sends
                )
                // Pausing cancels this task too, but leaves nobody else the clipboard belongs to.
                guard turn === pausedTurn || (isCurrent(turn) && !Task.isCancelled) else { return }
                if say(HUDCopy.cancelledKept, about: turn) {
                    handBack(transcript.text, of: turn)
                    noteCopyIsSaid(of: turn)
                }
            } catch where Self.isCancellation(error) || !isCurrent(turn) {
            } catch {
                self.show(.cancelled)
                self.hide(after: 0.8)
            }
        }
    }

    private func noteVocabulary(_ terms: [String], workspace: WorkspaceContext) {
        guard !terms.isEmpty, let directory = workspace.directory else { return }
        lastVocabulary = VocabularySnapshot(repository: directory.lastPathComponent, branch: workspace.gitBranch, terms: terms)
    }

    /// A chord means the paste prompt, not the dictation one: swap the pre-started process.
    private func prespawnForChord() {
        Task.detached(priority: .utility) {
            if let key = CLIPrespawner.chordGuess(policy: ProviderSettings.live(), executable: ClaudeCLIGenerator.resolvedExecutable) {
                CLIPrespawner.shared.prepare(key)
            }
        }
    }

    // MARK: Fix screenshot

    /// A screenshot read on this Mac, turned into a prompt for a coding agent. The rewrite model
    /// sees only what was said; the screenshot text is appended locally, redacted.
    private func runFix(
        _ turn: DictationTurn,
        image: Data,
        transcript: Transcript,
        destination: Destination,
        context: FocusContext,
        modifiers: GestureModifiers
    ) async throws {
        try checkCurrent(turn)
        turn.isScreenshotFix = true
        hudContext.mode = .fix
        show(.compiling(partial: "Reading the screenshot on this Mac…"))
        let read = try await ScreenshotOCR.read(image)
        try checkCurrent(turn)
        guard !read.isEmpty || !transcript.isEmpty else {
            show(.failed(message: HUDCopy.noTextInImage))
            hide(after: HUDCopy.rescueDuration)
            return
        }

        let override: EditLevel? = modifiers.contains(.control) ? .full : nil
        let decision = LevelHeuristic.decide(transcript: transcript.text, destination: destination, override: override)
        let choice = Self.fixChoice(asked: decision.transcript, level: decision.level, policy: ProviderSettings.live())
        show(.compiling(partial: transcript.isEmpty ? "" : "Writing the prompt…", provider: choice.map { HUDCopy.providerLabel($0) }))
        let prompter = ScreenshotPrompter(compiler: compiler)
        var result = try await SendLog.$current.withValue(rewriteLog(in: turn.sends)) {
            try await prompter.build(
                ask: decision.transcript,
                screenshot: read,
                destination: destination,
                level: decision.level,
                vocabulary: vocabulary.terms(for: context.workspace)
            ) { [weak self] partial in
                Task { @MainActor in
                    guard let self, self.isCurrent(turn), case let .compiling(_, provider) = self.hud else { return }
                    self.hud = .compiling(partial: partial, provider: provider)
                }
            }
        }
        try checkCurrent(turn)
        turn.trace.mark(.compileDone)
        result.requestJSON = turn.sends.last?.requestJSON ?? result.requestJSON

        let fix = FixPreview(result: result, showingWithout: false, heard: transcript.text, attempted: decision.level,
                             choice: Self.fixWentTo(turn.sends.last, planned: choice))
        turn.previewSignals = PreviewSignals()
        pending = Pending(
            turn: turn,
            transcript: transcript,
            compiled: Self.compiledFix(fix),
            destination: destination,
            bundleIdentifier: context.bundleIdentifier,
            fix: fix,
            sends: turn.sends
        )
        monitor.setPreviewMode(true)
        startPreviewTimeout()
        turn.trace.mark(.previewShown)
        showFix(fix, destination: destination)
    }

    /// Which provider a screenshot prompt's words go to. Nil when there is nothing to rewrite.
    /// `asked` is what was heard without a spoken level phrase. Decided before sending, never from
    /// the result: a raw fallback keeps no request, but its words were sent.
    static func fixChoice(asked: String, level: EditLevel, policy: ProviderPolicy) -> RoutingGenerator.Choice? {
        guard level != .verbatim, !asked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return RoutingGenerator.choice(policy: policy, level: level, transcript: asked)
    }

    /// Where a screenshot prompt's words went, now that the rewrite is over: where they were sent,
    /// or this Mac. Nil stays nil: there was nothing to rewrite.
    static func fixWentTo(_ sent: SendLog.Sent?, planned: RoutingGenerator.Choice?) -> RoutingGenerator.Choice? {
        sent?.choice ?? planned.map { _ in .init(provider: .local, escalated: false) }
    }

    /// What a screenshot prompt inserts and records in history.
    static func compiledFix(_ fix: FixPreview) -> CompiledPrompt {
        CompiledPrompt(
            text: fix.text,
            level: fix.result.level,
            usedRawFallback: fix.result.usedRawFallback,
            requestJSON: fix.result.requestJSON
        ).routed(by: fix.choice)
    }

    private func showFix(_ fix: FixPreview, destination: Destination) {
        let choice = fix.choice
        let notes = HUDCopy.fixNotes(fix.result, showingWithout: fix.showingWithout, attempted: fix.attempted, provider: choice?.provider)
        var source = HUDCopy.source(for: nil)
        if let choice {
            source = HUDCopy.source(for: choice.provider, escalated: choice.escalated) + " The screenshot text was not sent."
        }
        showPreview(PreviewHUD(
            text: fix.text,
            mode: .fix,
            destination: destination.displayName,
            label: fix.result.level.displayName,
            heard: fix.heard.isEmpty ? nil : fix.heard,
            notes: notes,
            source: source,
            hints: fix.result.lineCount > 0
                ? (fix.showingWithout ? "⏎ insert · ⇥ with screenshot · esc" : "⏎ insert · ⇥ without screenshot · esc")
                : "⏎ insert · esc"
        ))
    }

    /// Tab in a screenshot preview: with ⇄ without the screenshot text. Nothing is re-run.
    private func flipFix(_ pending: Pending) {
        guard var fix = pending.fix, fix.result.lineCount > 0 else { return }
        fix.showingWithout.toggle()
        var updated = pending
        updated.fix = fix
        updated.compiled.text = fix.text
        self.pending = updated
        startPreviewTimeout()
        showFix(fix, destination: pending.destination)
    }

    // MARK: Smart Paste

    /// The clipboard is the content and what was said is the instruction. Always previews:
    /// the text was not typed by the user, so they see it before it lands.
    private func runSmartPaste(
        _ turn: DictationTurn,
        clip: ClipContent,
        transcript: Transcript,
        destination: Destination,
        context: FocusContext,
        purpose: SmartPasteRequest.Purpose = .paste
    ) async throws {
        try checkCurrent(turn)
        let text: String
        switch clip {
        case let .text(value):
            text = value
        case let .image(data):
            // A screenshot into a coding agent becomes a bug prompt. Anywhere else, its text
            // is the clip.
            if SmartPaster.agentDestinations.contains(destination.id) {
                try await runFix(turn, image: data, transcript: transcript, destination: destination, context: context, modifiers: [])
                return
            }
            show(.compiling(partial: "Reading the screenshot on this Mac…"))
            let read = try await ScreenshotOCR.read(data)
            try checkCurrent(turn)
            guard !read.isEmpty else {
                show(.failed(message: HUDCopy.noTextInImage))
                hide(after: HUDCopy.rescueDuration)
                return
            }
            text = read.text
        case .empty:
            show(.failed(message: HUDCopy.emptyClipboard))
            hide(after: HUDCopy.rescueDuration)
            return
        case let .refused(reason):
            show(.failed(message: reason.message))
            hide(after: HUDCopy.rescueDuration)
            return
        }

        // One paster for the whole request, so a failure names the provider it was sent to.
        let paster = makePaster()
        let pasteProvider = transcript.isEmpty ? nil : HUDCopy.providerLabel(.init(provider: paster.provider, escalated: false))
        show(.compiling(partial: "", provider: pasteProvider))
        let request = SmartPasteRequest(
            clip: text,
            instruction: transcript.text,
            destination: destination,
            vocabulary: vocabulary.terms(for: context.workspace),
            purpose: purpose
        )
        let result: SmartPasteResult
        do {
            result = try await SendLog.$current.withValue(rewriteLog(in: turn.sends)) {
                try await paster.paste(request) { [weak self] partial in
                    Task { @MainActor in
                        guard let self, self.isCurrent(turn), case let .compiling(_, provider) = self.hud else { return }
                        self.hud = .compiling(partial: partial, provider: provider)
                    }
                }
            }
        } catch where !isCurrent(turn) {
            throw CancellationError()
        } catch let error as SmartPasteError {
            show(.failed(message: error.localizedDescription))
            hide(after: HUDCopy.rescueDuration)
            return
        } catch where Self.isCancellation(error) {
            throw error
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            // An edit that cannot be rewritten leaves the selection exactly as it was.
            if purpose == .edit {
                show(.failed(message: HUDCopy.editProviderFailed(paster.provider, reason: reason)))
                hide(after: HUDCopy.rescueDuration)
                return
            }
            // The provider failed or could not be reached. Offer the clip unchanged rather
            // than a blank or a vanished overlay.
            result = paster.unchanged(request, note: HUDCopy.providerFailed(paster.provider, reason: reason), afterFailing: error)
        }
        try checkCurrent(turn)
        turn.trace.mark(.compileDone)

        let paste = PastePreview(result: result, showingAsCopied: false, purpose: purpose)
        turn.previewSignals = PreviewSignals()
        pending = Pending(
            turn: turn,
            transcript: transcript,
            compiled: CompiledPrompt(text: result.insertText, level: .medium, requestJSON: result.requestJSON),
            destination: destination,
            bundleIdentifier: context.bundleIdentifier,
            paste: paste,
            sends: turn.sends
        )
        monitor.setPreviewMode(true)
        startPreviewTimeout()
        turn.trace.mark(.previewShown)
        showPaste(paste, destination: destination, heard: transcript.text)
    }

    private func showPaste(_ paste: PastePreview, destination: Destination, heard: String) {
        let result = paste.result
        let flippable = result.asCopiedText != result.insertText
        let rewritten = !paste.showingAsCopied && result.outcome == .rewritten
        var notes: [String] = []
        if let note = result.note { notes.append(note) }
        if rewritten, let numbers = result.numberSummary { notes.append(numbers) }
        let edit = paste.isEdit
        let verb = edit ? "replace" : "paste"
        showPreview(PreviewHUD(
            text: paste.showingAsCopied ? result.asCopiedText : result.insertText,
            mode: edit ? .edit : .paste,
            destination: destination.displayName,
            label: rewritten ? "Rewritten" : (edit ? "Original" : "As copied"),
            heard: heard,
            notes: notes,
            // Honest about the request even when the original is on screen: the clip was sent.
            source: Self.pasteSource(result, isEdit: edit),
            hints: flippable
                ? (paste.showingAsCopied ? "⏎ \(verb) · ⇥ rewritten · esc" : (edit ? "⏎ replace · ⇥ original · esc" : "⏎ paste · ⇥ paste original · esc"))
                : "⏎ \(verb) · esc"
        ))
    }

    /// Where the clip went. A rejected rewrite was still sent; a failed request may have been.
    static func pasteSource(_ result: SmartPasteResult, isEdit: Bool) -> String {
        HUDCopy.pasteSource(for: result.sentTo, rewritten: result.sentTo != nil, isEdit: isEdit, failed: result.outcome == .asCopied)
    }

    /// Tab in a Smart Paste preview: as copied ⇄ rewritten. Nothing is sent again.
    private func flipPaste(_ pending: Pending) {
        guard var paste = pending.paste, paste.result.asCopiedText != paste.result.insertText else { return }
        paste.showingAsCopied.toggle()
        var updated = pending
        updated.paste = paste
        updated.compiled.text = paste.showingAsCopied ? paste.result.asCopiedText : paste.result.insertText
        self.pending = updated
        startPreviewTimeout()
        showPaste(paste, destination: pending.destination, heard: pending.transcript.text)
    }

    /// Runs the compiler, streaming partial text into the overlay as it arrives.
    private func compile(
        _ turn: DictationTurn,
        transcript: String,
        destination: Destination,
        context: FocusContext,
        modifiers: GestureModifiers,
        sends: SendLog
    ) async throws -> (CompiledPrompt, attempted: EditLevel) {
        // Shift with the trigger means "insert exactly what I said"; Control forces a full
        // compile even for a short utterance.
        let override: EditLevel? = modifiers.contains(.shift) ? .verbatim
            : modifiers.contains(.control) ? .full
            : nil
        let decision = LevelHeuristic.decide(
            transcript: transcript,
            destination: destination,
            override: override
        )
        Log.compile.info("Level \(decision.level.rawValue, privacy: .public) for \(destination.id, privacy: .public): \(decision.reason, privacy: .public)")

        guard decision.level != .verbatim else {
            return (CompiledPrompt(text: decision.transcript, level: .verbatim), .verbatim)
        }

        let choice = RoutingGenerator.choice(policy: ProviderSettings.live(), level: decision.level, transcript: decision.transcript)
        show(.compiling(partial: "", provider: HUDCopy.providerLabel(choice)))
        let compiled = try await runCompiler(
            turn,
            transcript: decision.transcript,
            level: decision.level,
            destination: destination,
            workspace: context.workspace,
            sends: sends
        )
        return (compiled, decision.level)
    }

    /// The preview for a dictation, with the line that says where the words went. Read from the
    /// prompt, never from Settings, which may have changed since: a guardrail fallback still
    /// sent the words, even though the raw transcript is shown. `sent` is what any version of
    /// this dictation sent, so a version made on this Mac never claims the words stayed here
    /// when another one went out.
    static func dictationPreview(
        _ compiled: CompiledPrompt,
        destination: Destination,
        attempted: EditLevel,
        sent: SendLog.Sent?
    ) -> PreviewHUD {
        let source = dictationSource(compiled, sent: sent)
        var notes: [String] = []
        if let note = HUDCopy.technicalNote(attempted: attempted, provider: compiled.sentTo ?? .local, level: compiled.level, usedRawFallback: compiled.usedRawFallback) {
            notes.append(note)
        }
        if compiled.usedRawFallback {
            notes.append(HUDCopy.rawFallback)
        }
        return PreviewHUD(
            text: compiled.text,
            mode: .dictate,
            destination: destination.displayName,
            label: compiled.level.displayName,
            notes: notes,
            source: source,
            hints: "⏎ insert · ⇥ ⇧⇥ or 1–4 level · R start over · esc"
        )
    }

    static func dictationSource(_ compiled: CompiledPrompt, sent: SendLog.Sent?) -> String {
        if compiled.sentTo == nil, let sent { return HUDCopy.sourceOfAnotherVersion(sent.choice.provider) }
        return HUDCopy.source(for: compiled.sentTo, escalated: compiled.escalated)
    }

    /// The card while another level is written: the old text, dimmed. The new request may leave
    /// at any moment, so the card stops saying the words stayed here before it does.
    static func rewritingPreview(_ shown: PreviewHUD, at level: EditLevel, sent: SendLog.Sent?) -> PreviewHUD {
        var stale = shown
        stale.isStale = true
        stale.notes = ["Rewriting at \(level.displayName)…"]
        stale.source = sent.map { HUDCopy.source(for: $0.choice.provider) } ?? ""
        return stale
    }

    /// One compiler call with its deltas wired to the overlay.
    private func runCompiler(
        _ turn: DictationTurn,
        transcript: String,
        level: EditLevel,
        destination: Destination,
        workspace: WorkspaceContext,
        sends: SendLog
    ) async throws -> CompiledPrompt {
        // The project's own words, so "aut midway" can come back as "auth middleware".
        // Spelling authority only: the compiler is told never to introduce a term from here
        // that the speaker did not say.
        let terms = vocabulary.terms(for: workspace)
        noteVocabulary(terms, workspace: workspace)
        return try await rewriteLog(in: sends).track {
            try await compiler.compile(
                CompileRequest(
                    transcript: transcript,
                    level: level,
                    destination: destination.id,
                    instructions: destination.instructions,
                    vocabulary: terms
                )
            ) { [weak self] partial in
                Task { @MainActor in
                    guard let self, self.isCurrent(turn), case let .compiling(_, provider) = self.hud else { return }
                    self.hud = .compiling(partial: partial, provider: provider)
                    if turn.trace.offset(of: .compileFirstToken) == nil {
                        turn.trace.mark(.compileFirstToken)
                    }
                }
            }
        }
    }

    /// The user switched apps between speaking and the insert.
    private struct FocusMoved: Error {
        let from: String
        let to: String
    }

    private func insert(
        _ turn: DictationTurn,
        _ compiled: CompiledPrompt,
        transcript: Transcript,
        destination: Destination,
        sends: SendLog,
        intendedFor bundleIdentifier: String? = nil,
        paste: PastePreview? = nil,
        accepted: Bool = false
    ) async throws {
        do {
            try await inserter.insert(compiled.text, strategy: destination.strategy, leavesCopy: { [weak self] in
                turn.isKeptOffClipboard = self?.leavesNewerCopy(turn, accepted: accepted) ?? false
                return !turn.isKeptOffClipboard
            }, confirm: { [weak self] in
                // Asked again at the last moment. Return pressed on the card is the user's word
                // that this goes in; without it, a dictation that was replaced stays out.
                if !accepted { try self?.checkCurrent(turn) }
                // The text was shaped for one particular app. A compile takes seconds, and the
                // user is free to switch windows while it runs, so paste only where the dictation
                // was aimed. Without this, dictating into Slack and then switching to a terminal
                // put the message into the shell.
                if let intended = bundleIdentifier,
                   let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                   front != intended {
                    throw FocusMoved(from: intended, to: front)
                }
            }, onPosted: { turn.trace.mark(.pasted) })
        } catch let moved as FocusMoved {
            Log.insert.info("Focus moved from \(moved.from, privacy: .public) to \(moved.to, privacy: .public); not inserting")
            // A dictation is handed back on the clipboard. A Smart Paste is not: the user's
            // own clip is still there, and replacing it would lose the thing they copied.
            // A dictation or an edit hands its text back. A Smart Paste leaves the user's clip.
            let keepsClip = paste.map { !$0.isEdit } ?? false
            let isCopied = !keepsClip && !leavesNewerCopy(turn, accepted: accepted)
            if isCopied { handBack(compiled.text, of: turn) }
            let isSaid = say(HUDCopy.focusMoved(to: destination.displayName, isPaste: keepsClip), about: turn)
            if savesHandedBack(turn, accepted: accepted, copied: isCopied, isSaid: isSaid) {
                record(turn, transcript: transcript, compiled: compiled, destination: destination, status: .cancelled, sends: sends, paste: paste)
            }
            return
        } catch let error as InsertionError {
            if case .secureInputActive = error {
                turn.wasBesidePasswordField = true
                // `report` says it for the current dictation, and nothing for any other.
                let isCopied = !turn.isKeptOffClipboard
                let isSaid = isCurrent(turn) || (isCopied && sayLate(HUDCopy.sentence(error.localizedDescription)))
                if savesHandedBack(turn, accepted: accepted, copied: isCopied, isSaid: isSaid) {
                    record(turn, transcript: transcript, compiled: compiled, destination: destination, status: .failed, sends: sends, paste: paste)
                }
                throw error
            }
            // The paste itself failed. Hand the text back rather than losing it.
            let keepsClip = paste.map { !$0.isEdit } ?? false
            let isCopied = !keepsClip && !leavesNewerCopy(turn, accepted: accepted)
            if isCopied { handBack(compiled.text, of: turn) }
            let isSaid = say(HUDCopy.insertFailed(error.localizedDescription, isPaste: keepsClip), about: turn)
            if savesHandedBack(turn, accepted: accepted, copied: isCopied, isSaid: isSaid) {
                record(turn, transcript: transcript, compiled: compiled, destination: destination, status: .failed, sends: sends, paste: paste)
            }
            return
        }
        turn.trace.mark(.inserted)
        if isCurrent(turn) {
            show(.inserted(into: destination.displayName, pasted: paste.map { !$0.isEdit } ?? false, landing: Landing(destinationID: destination.id)))
            hide(after: 1.0)
        }
        record(turn, transcript: transcript, compiled: compiled, destination: destination, status: .inserted, sends: sends, paste: paste)
        lastInsert = (id: turn.trace.id.uuidString, bundle: bundleIdentifier, at: Date())
        Log.timing.info("Dictation timings: \(turn.trace.summary(), privacy: .public)")
    }

    /// Whether words that could not be inserted go to history. Beside a password field they may be
    /// private, so nothing more is kept than it takes not to lose them. Accepted words are saved
    /// unless they were `copied` and the overlay said so.
    private func savesHandedBack(_ turn: DictationTurn, accepted: Bool, copied: Bool, isSaid: Bool) -> Bool {
        // Said means no newer dictation has the overlay, so the field is beside these words even if
        // pausing has let them go.
        if isSaid, inserter.isBesidePasswordField { turn.wasBesidePasswordField = true }
        guard turn.wasBesidePasswordField else { return true }
        return accepted && !(copied && isSaid)
    }

    /// Says what became of a dictation's words, and returns whether it could.
    private func say(_ message: String, about turn: DictationTurn) -> Bool {
        guard isCurrent(turn) else { return sayLate(message) }
        show(.failed(message: message))
        hide(after: HUDCopy.rescueDuration)
        return true
    }

    /// For a dictation that another has replaced, or that pausing let go. What a newer one is
    /// showing stays, its last message included, unless that is only "Cancelled".
    private func sayLate(_ message: String) -> Bool {
        (hud == .hidden || hud == .cancelled) && sayBetweenDictations(message)
    }

    // MARK: Preview keys

    func handlePreview(_ key: PreviewKey) {
        guard let pending else {
            monitor.setPreviewMode(false)
            return
        }
        pending.turn.previewSignals.noteKey(key)
        switch key {
        case .insert:
            clearPending()
            // The compiled text was shaped for a particular app, and the preview may have sat
            // there while the user switched windows. `insert` re-checks the frontmost app
            // immediately before pasting — a narrower window than checking here — and hands the
            // abandoned prompt back or records it, rather than dropping it silently.
            //
            // Deliberately not held in `activeWork`. Insertion is chunked and sleeps between
            // chunks, so those sleeps are cancellation points: letting the next dictation
            // cancel this would leave half a prompt in the editor and the clipboard
            // unrestored. Once a paste has started it must be allowed to finish.
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.insert(
                        pending.turn,
                        pending.compiled,
                        transcript: pending.transcript,
                        destination: pending.destination,
                        sends: pending.sends,
                        intendedFor: pending.bundleIdentifier,
                        paste: pending.paste,
                        accepted: true
                    )
                } catch {
                    self.report(error, in: pending.turn)
                    // Nothing on screen says it failed when another dictation has the overlay. For an
                    // `InsertionError`, `insert` has already settled whether to save it.
                    guard !self.isCurrent(pending.turn), !pending.turn.isSaved, !(error is InsertionError) else { return }
                    self.record(
                        pending.turn,
                        transcript: pending.transcript,
                        compiled: pending.compiled,
                        destination: pending.destination,
                        status: .failed,
                        sends: pending.sends,
                        paste: pending.paste
                    )
                }
            }

        case .cycleLevel, .cycleBack:
            if pending.paste != nil {
                flipPaste(pending)
            } else if pending.fix != nil {
                flipFix(pending)
            } else {
                let target = key == .cycleLevel
                    ? pending.requestedLevel.cycled
                    : PreviewLevels.previous(before: pending.requestedLevel)
                recompile(pending, at: target)
            }

        case .levelVerbatim, .levelLight, .levelMedium, .levelFull:
            guard pending.paste == nil, pending.fix == nil else { return }
            let number = [PreviewKey.levelVerbatim, .levelLight, .levelMedium, .levelFull].firstIndex(of: key)! + 1
            if let target = PreviewLevels.level(forNumber: number), target != pending.requestedLevel {
                recompile(pending, at: target)
            }

        case .scrollUp, .scrollDown:
            guard var model = lastPreview else { return }
            let step = key == .scrollUp ? -PreviewLevels.scrollStep : PreviewLevels.scrollStep
            let lines = model.text.components(separatedBy: "\n").count
            model.scrollLine = min(max(0, model.scrollLine + step), max(0, lines - 1))
            startPreviewTimeout()
            showPreview(model)

        case .cancel:
            clearPending()
            recordCancelled(pending)
            show(.cancelled)
            hide(after: 0.6)

        case .rerecord:
            clearPending()
            hide(after: 0)
        }
    }

    /// Stops the rewrite in progress. Its log is closed first, so once this returns it has either
    /// sent the words and said so, or never will.
    private func stopRewrite() {
        rewriteSends?.close()
        rewriteSends = nil
        activeWork?.cancel()
    }

    /// Words just left for Claude: whatever is on screen while the rewrite runs says so.
    private func noteSent(_ sent: SendLog.Sent, in dictation: SendLog) {
        if case let .compiling(partial, _) = hud, dictation === currentSends {
            hud = .compiling(partial: partial, provider: HUDCopy.providerLabel(sent.choice))
        } else if var shown = lastPreview, shown.isStale, dictation === pending?.sends, case .preview = hud {
            shown.source = HUDCopy.source(for: sent.choice.provider, escalated: sent.choice.escalated)
            showPreview(shown)
        }
    }

    /// A log for one rewrite of `dictation` that keeps the overlay honest as the words go.
    private func rewriteLog(in dictation: SendLog) -> SendLog {
        currentSends = dictation
        let log = SendLog(partOf: dictation) { [weak self, weak dictation] sent in
            Task { @MainActor in
                guard let self, let dictation else { return }
                self.noteSent(sent, in: dictation)
            }
        }
        rewriteSends = log
        return log
    }

    /// Recompiles the same transcript at a different level, so a wrong guess costs one key
    /// rather than another recording.
    private func recompile(_ pending: Pending, at level: EditLevel) {
        pending.turn.previewSignals.noteLevel(level)
        let source = LevelHeuristic.source(for: level, transcript: pending.transcript.text)
        stopRewrite()
        // Already compiled at this level: instant, nothing sent again.
        if let cached = pending.levels.cached(level) {
            var updated = pending
            updated.compiled = cached
            updated.requestedLevel = level
            self.pending = updated
            startPreviewTimeout()
            showPreview(Self.dictationPreview(cached, destination: pending.destination, attempted: level, sent: pending.sends.last))
            return
        }
        // Keep the current text up, dimmed, rather than blanking it for the 6 to 10 seconds a
        // subscription compile can take.
        if let shown = lastPreview {
            showPreview(Self.rewritingPreview(shown, at: level, sent: pending.sends.last))
        } else {
            let choice = RoutingGenerator.choice(policy: ProviderSettings.live(), level: level, transcript: source)
            show(.compiling(partial: "", provider: HUDCopy.providerLabel(pending.sends.last?.choice ?? choice)))
        }
        activeWork = Task { [weak self] in
            guard let self else { return }
            do {
                let compiled: CompiledPrompt
                if level == .verbatim {
                    compiled = CompiledPrompt(text: source, level: .verbatim)
                } else {
                    compiled = try await self.runCompiler(
                        pending.turn,
                        transcript: source,
                        level: level,
                        destination: pending.destination,
                        workspace: pending.turn.capturedContext.workspace,
                        sends: pending.sends
                    )
                }
                // Answered, or another key pressed, while this one ran.
                try Task.checkCancellation()
                var updated = pending
                updated.compiled = compiled
                updated.requestedLevel = level
                updated.levels.store(compiled, requested: level)
                self.pending = updated
                // The preview is being used, so give it a fresh 90 s. Otherwise a few level
                // changes run the original deadline out mid-decision and the prompt vanishes.
                self.startPreviewTimeout()
                self.showPreview(Self.dictationPreview(
                    compiled,
                    destination: pending.destination,
                    attempted: level,
                    sent: pending.sends.last
                ))
            } catch where Self.isCancellation(error) {
                // Superseded by another key press.
            } catch {
                self.report(error, in: pending.turn, rescuing: pending.transcript.text)
            }
        }
    }

    /// The card was answered, replaced or ran out. A rewrite still on its way must not send the
    /// words after that, nor bring the card back when it finishes.
    private func clearPending() {
        if pending != nil { stopRewrite() }
        pending = nil
        previewTimeout?.cancel()
        previewTimeout = nil
        monitor.setPreviewMode(false)
    }

    /// A preview that is never answered releases itself, so the preview keys cannot be held
    /// hostage by a window the user walked away from.
    private func startPreviewTimeout() {
        previewTimeout?.cancel()
        previewTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.previewLifetime ?? 0))
            guard !Task.isCancelled, let self, let pending = self.pending else { return }
            Log.app.info("Preview expired without an answer; releasing the preview keys")
            self.clearPending()
            let keepsClip = pending.paste.map { !$0.isEdit } ?? false
            if !keepsClip { handBack(pending.compiled.text, of: pending.turn) }
            self.show(.failed(message: HUDCopy.previewExpired(isPaste: keepsClip)))
            if !keepsClip { noteCopyIsSaid(of: pending.turn) }
            self.hide(after: HUDCopy.rescueDuration)
        }
    }

    // MARK: Copy and paste again

    /// The menu's "Copy": the last dictation, on the clipboard.
    func copyLastDictation() {
        do {
            guard let text = try lastDictationText() else {
                sayBetweenDictations(HUDCopy.nothingToCopy)
                return
            }
            copyForUser(text, false)
        } catch {
            Log.app.error("Could not read the last dictation: \(error.localizedDescription, privacy: .public)")
            sayBetweenDictations(HUDCopy.historyUnreadableForCopy)
        }
    }

    private func lastDictationText() throws -> String? {
        guard let queue = history ?? Database.queue else { throw DatabaseError(message: "not open") }
        return try Database.lastDictationText(in: queue)
    }

    /// The menu's "Paste again": the last dictation, into the app that was in front.
    func pasteAgain(into app: pid_t?) async {
        let text: String?
        do {
            text = try lastDictationText()
        } catch {
            Log.app.error("Could not read the last dictation: \(error.localizedDescription, privacy: .public)")
            sayBetweenDictations(HUDCopy.historyUnreadable)
            return
        }
        guard let text else {
            sayBetweenDictations(HUDCopy.nothingToPasteAgain)
            return
        }
        do {
            try await inserter.paste(text, into: app, leavesCopy: { [weak self] in self?.overlayIsFree ?? false })
        } catch {
            Log.insert.error("Could not paste the last dictation: \(error.localizedDescription, privacy: .public)")
            // Copied only when the overlay can say so. During a dictation it can't, and the words
            // are still in History.
            guard overlayIsFree else { return }
            if case InsertionError.secureInputActive = error {
                // Already on the clipboard, marked so clipboard managers skip it. A plain copy
                // would undo that.
                sayBetweenDictations(HUDCopy.sentence(error.localizedDescription))
            } else {
                copyForUser(text, inserter.isBesidePasswordField)
                sayBetweenDictations(HUDCopy.insertFailed(error.localizedDescription, isPaste: false))
            }
        }
    }

    /// Whether no dictation is using the overlay. Recording is asked for separately: with Right
    /// Command or Right Option as the trigger, the capsule shows a moment after the key goes down.
    private var overlayIsFree: Bool { hudPhase == .idle && !monitor.isRecording }

    /// A message that belongs to no dictation. It never replaces one's overlay, nor hides it later.
    /// Returns whether it was said.
    @discardableResult
    private func sayBetweenDictations(_ message: String) -> Bool {
        guard overlayIsFree else { return false }
        // Not the last dictation's app, mode or length.
        hudContext = HUDContext(notch: NotchGeometry.pointerScreen.flatMap(NotchGeometry.layout(for:)))
        show(.failed(message: message))
        hide(after: HUDCopy.rescueDuration)
        return true
    }

    // MARK: Errors and history

    /// Cancellation reaches here in two shapes: Swift's own `CancellationError`, and
    /// `GenerationError.cancelled`, which `Compiler` and `ClaudeCLIGenerator` throw in its place.
    /// Treating the second as a real failure is what let an abandoned dictation clear the
    /// overlay belonging to the dictation that replaced it, and dismiss it 2.5 s later.
    ///
    /// Whatever a cancelled task throws is a cancellation too: a request cut off by Esc or Return
    /// can end in any network error, and none of them is news to the user.
    static func isCancellation(_ error: any Error, taskIsCancelled: Bool = Task.isCancelled) -> Bool {
        if taskIsCancelled || error is CancellationError { return true }
        if (error as? URLError)?.code == .cancelled { return true }
        if case GenerationError.cancelled = error { return true }
        return false
    }

    private func report(_ error: any Error, in turn: DictationTurn, rescuing words: String? = nil) {
        guard isCurrent(turn) else {
            // The overlay belongs to a newer dictation.
            Log.app.error("An earlier dictation failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        var message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = message
        var isCopied = false
        if let words, !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !(error is InsertionError) {
            handBack(words, of: turn)
            message = HUDCopy.failedWithWordsCopied(message)
            isCopied = true
        } else {
            message = HUDCopy.sentence(message)
        }
        // Critical: an error while a preview is up must release the preview keys. Leaving
        // them captured swallows Return, Tab, Escape and R across every app, with no visible
        // overlay explaining why, and the user's natural recovery (pressing Return) would
        // paste stale text into whatever is focused now.
        clearPending()
        show(.failed(message: message))
        if isCopied { noteCopyIsSaid(of: turn) }
        // Secure input leaves the transcript on the clipboard, so that message needs longer.
        hide(after: HUDCopy.rescueDuration)
        Log.app.error("Dictation failed: \(message, privacy: .public)")
    }

    /// "Inserted as said" is only true of words that were inserted: a cancelled or failed one
    /// keeps its own status even when every rewrite was rejected.
    static func historyStatus(_ status: DictationRecord.Status, usedRawFallback: Bool) -> DictationRecord.Status {
        status == .inserted && usedRawFallback ? .rawFallback : status
    }

    /// The row for a dictation. `sent` is what any version of it sent: a version made on this Mac
    /// is still recorded as sent, with the request that went, when another one left.
    static func historyRow(
        id: String,
        said: String,
        compiled: CompiledPrompt,
        destination: Destination,
        status: DictationRecord.Status,
        sent: SendLog.Sent?
    ) -> DictationRecord {
        let ownRequest = compiled.sentTo == nil && sent != nil ? nil : compiled.requestJSON
        return DictationRecord(
            id: id,
            createdAt: Date(),
            destination: destination.id,
            level: compiled.level.rawValue,
            rawTranscript: said,
            compiledText: compiled.text,
            requestJSON: ownRequest ?? sent?.requestJSON,
            status: historyStatus(status, usedRawFallback: compiled.usedRawFallback),
            provider: (compiled.sentTo ?? sent?.choice.provider)?.rawValue ?? "local"
        )
    }

    /// The card went away without being inserted. Words said or dropped beside a password field are
    /// not saved.
    private func recordCancelled(_ pending: Pending) {
        notePasswordField(pending.turn)
        guard !pending.turn.wasBesidePasswordField else { return }
        record(
            pending.turn,
            transcript: pending.transcript,
            compiled: pending.compiled,
            destination: pending.destination,
            status: .cancelled,
            sends: pending.sends,
            paste: pending.paste
        )
    }

    /// Another dictation started before this one had anything to show. What was said still goes to
    /// history, because the recording is gone, unless a password field was seen beside it. After
    /// pausing, one may have come up while the words were still being worked on.
    private func recordReplaced(_ turn: DictationTurn, said: String) {
        notePasswordField(turn)
        guard !turn.isSaved, !turn.wasBesidePasswordField, !said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // What was said about a clip, a screenshot or a selection is an instruction. It is kept as what was
        // said, never as a result that "Paste again" could put into an app.
        let isInstruction = turn.pasteRead != nil || turn.editRead != nil
        var paste: PastePreview?
        if isInstruction, !turn.isScreenshotFix {
            let sent = turn.sends.last
            let nothing = SmartPasteResult(
                insertText: "", historyText: "", outcome: .asCopied, requestJSON: sent?.requestJSON,
                asCopiedText: "", asCopiedHistoryText: "", sentTo: sent?.choice.provider
            )
            paste = PastePreview(result: nothing, showingAsCopied: false, purpose: turn.editRead != nil ? .edit : .paste)
        }
        record(
            turn,
            transcript: Transcript(text: said, confidence: 1, audioDuration: 0, processingTime: 0),
            compiled: turn.compiled ?? CompiledPrompt(text: isInstruction ? "" : said, level: .verbatim),
            destination: turn.destination ?? DestinationResolver.resolve(turn.capturedContext),
            status: .cancelled,
            sends: turn.sends,
            paste: paste
        )
    }

    private func record(
        _ turn: DictationTurn,
        transcript: Transcript,
        compiled: CompiledPrompt,
        destination: Destination,
        status: DictationRecord.Status,
        sends: SendLog,
        paste: PastePreview? = nil
    ) {
        let sent = sends.close()
        turn.isSaved = true
        guard let queue = history ?? Database.queue else { return }
        // A Smart Paste writes its own row: what went into the field may hold a secret the
        // user copied, put back on this Mac, and history must never keep that.
        var record = paste?.historyResult.record(
            id: turn.trace.id.uuidString,
            instruction: transcript.text,
            destination: destination,
            status: status,
            purpose: paste?.purpose ?? .paste
        ) ?? Self.historyRow(
            id: turn.trace.id.uuidString,
            said: transcript.text,
            compiled: compiled,
            destination: destination,
            status: status,
            sent: sent
        )
        // Saved after a newer one began, so it is dated when it was said. Otherwise it would be the
        // newest in history, and what "Paste again" pastes.
        if !isCurrent(turn), let startedAt = turn.startedAt { record.createdAt = startedAt }
        record.app = turn.listeningApp
        record.bundleId = turn.recordedIdentity.bundleID
        record.urlHost = turn.recordedIdentity.host
        record.mode = (paste.map { $0.isEdit ? DictationMode.edit : .smartPaste }
            ?? (turn.isScreenshotFix ? .screenshotFix : .dictate)).rawValue
        record.firstAction = turn.previewSignals.firstAction
        record.levelsTried = turn.previewSignals.levelsText(including: compiled.level)
        record.insertedLevel = status == .inserted ? compiled.level.rawValue : nil
        record.provenance = DictationRecord.provenance(isEdit: paste?.isEdit ?? false, isPaste: paste != nil, isScreenshot: turn.isScreenshotFix)
        record.startSource = turn.startSource.rawValue
        // Each row is written once; the signals that follow it are counted onto it.
        turn.previewSignals = PreviewSignals()
        let saved = record
        let timings = StageTimingRecord.rows(for: turn.trace, dictationId: record.id)
        Task.detached {
            do {
                try await queue.write { db in
                    try saved.insert(db)
                    for var row in timings { try row.insert(db) }
                }
            } catch {
                Log.db.error("Could not save dictation: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Overlay

    private var elapsed: TimeInterval {
        current.startedAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    private func showPreview(_ model: PreviewHUD) {
        lastPreview = model
        show(.preview(model))
    }

    private func show(_ state: HUDState) {
        if let words = HUDAnnouncement.text(for: state, previous: hud) {
            HUDAnnouncement.post(words)
        }
        hud = state
        guard showsOverlay else { return }
        if panel == nil {
            panel = HUDPanel { [selfBox] in
                HUDHost(box: selfBox)
            }
        }
        panel?.present()
    }

    /// Hides the overlay. Always releases the preview keys first: an invisible overlay must
    /// never still be capturing Return, Tab, Escape and R.
    /// The capsule and the meter. With Right Command or Right Option as the trigger, a hold that
    /// turns out to be ⌘C or an ⌥ character is cancelled within 150 ms, so the capsule waits that
    /// long rather than flashing on every shortcut. fn and ordinary keys show it at once.
    private func revealListening() {
        revealTask?.cancel()
        guard currentTrigger.isShortcutModifier else {
            show(.listening(level: 0, seconds: 0, locked: false, app: current.listeningApp))
            startMeter()
            return
        }
        revealTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, monitor.isRecording else { return }
            show(.listening(level: 0, seconds: 0, locked: false, app: current.listeningApp))
            startMeter()
        }
    }

    private func hide(after delay: TimeInterval) {
        revealTask?.cancel()
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled else { return }
            self?.hideNow()
        }
    }

    private func hideNow() {
        revealTask?.cancel()
        dismissTask?.cancel()
        clearPending()
        hud = .hidden
        panel?.dismiss()
    }

    private func startMeter() {
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.meterTick() }
        }
        // Common modes, not the default one. While a menu is open or a window is being
        // dragged the main run loop is in tracking mode and a default-mode timer stops firing
        // — which would freeze the meter, and, far worse, suspend the silence detector and
        // the hold ceiling: the two things that end a dictation nobody is watching.
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    /// Thirty times a second while recording.
    func meterTick() {
        // A field that comes and goes is seen here and nowhere else.
        notePasswordField(current)
        let locked = monitor.isLocked
        hud = .listening(
            level: capture.currentLevel,
            seconds: elapsed,
            locked: locked,
            partial: current.livePartial,
            mode: current.pasteRead != nil ? .paste : current.editRead != nil ? .edit : .dictate,
            app: current.listeningApp
        )
        // Hands-free stops itself once the room goes quiet.
        if HandsFreeSettings.shouldStop(locked: locked, silenceSeconds: capture.silenceSeconds, limit: silenceLimit) {
            monitor.reportSilenceTimeout()
        }
        // A tap-started session nobody is attending: dropped if it heard nothing at all,
        // finished after a minute without new words even in tap-again mode.
        if !heardSpeech, TapSessionGuard.heardSpeech(elapsed: elapsed, silenceSeconds: capture.silenceSeconds) {
            heardSpeech = true
        }
        switch TapSessionGuard.verdict(startedByTap: current.startSource.isPalm, elapsed: elapsed,
                                       silenceSeconds: capture.silenceSeconds, heardSpeech: heardSpeech,
                                       silenceLimit: silenceLimit) {
        case .keep:
            break
        case .cancelQuietStart:
            Log.app.info("Tap-started session heard nothing in \(Int(TapSessionGuard.quietStart), privacy: .public) s; dropped")
            monitor.reportQuietStart()
        case .endIdle:
            Log.app.info("Tap-started session had no new words for \(Int(TapSessionGuard.idleEnd), privacy: .public) s; finishing")
            monitor.reportSilenceTimeout()
        }
        // A key-up that never arrives would otherwise record forever. Escape cannot
        // rescue that under Secure Input, where key events are suppressed, so the
        // ceiling is the only way out.
        if elapsed >= maximumHold {
            Log.hotkey.error("Trigger held past \(self.maximumHold, privacy: .public)s; finishing")
            monitor.reportHoldTimeout()
        }
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
    }
}

/// Weak holder that lets the hotkey callback reach the controller owning the monitor.
private final class ControllerBox: @unchecked Sendable {
    weak var controller: DictationController?
}

/// Bridges the observable controller into the panel's SwiftUI content.
///
/// The reference is weak, through the box, and has to be. The controller owns the panel, the
/// panel's hosting view owns this root view: a strong reference here closes that loop and
/// neither object is ever released, taking the audio engine and the event tap with them.
/// Observation is unaffected, because `hud` is read inside `body`, which is exactly where
/// `@Observable` registers the dependency.
private struct HUDHost: View {
    let box: ControllerBox

    var body: some View {
        HUDView(state: box.controller?.hud ?? .hidden, context: box.controller?.hudContext ?? HUDContext())
    }
}

/// The project words a dictation used, as the Vocabulary pane shows them.
struct VocabularySnapshot: Equatable, Sendable {
    var repository: String
    var branch: String?
    var terms: [String]
}
